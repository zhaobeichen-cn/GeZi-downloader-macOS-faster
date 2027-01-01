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
import GeZiCore

/// Configuration & specification for a single file download job.
public struct DownloadJobSpec: Sendable {
    public let id: UUID
    public let panKind: PanKind
    public let fileName: String
    public let destinationPath: String
    public let initialUrl: String
    public let expectedSize: Int64
    public let sourceKey: String
    public let headers: [String: String]
    public let maxConnections: Int
    public let hddMaxConnections: Int
    public let strictVerify: Bool
    public let useSystemProxy: Bool
    public let expectedMd5: String?
    public let expectedSha1: String?
    public let expectedSha256: String?
    public let protocolMode: PanProtocolMode
    public let memoryBufferBytes: Int64
    public let initialLinkSnapshot: String
    public let forceHdd: Bool?

    public init(
        id: UUID = UUID(),
        panKind: PanKind,
        fileName: String,
        destinationPath: String,
        initialUrl: String,
        expectedSize: Int64 = 0,
        sourceKey: String = "",
        headers: [String: String] = [:],
        maxConnections: Int = 64,
        hddMaxConnections: Int = 128,
        strictVerify: Bool = false,
        useSystemProxy: Bool = false,
        expectedMd5: String? = nil,
        expectedSha1: String? = nil,
        expectedSha256: String? = nil,
        protocolMode: PanProtocolMode = .auto,
        memoryBufferBytes: Int64 = 0,
        initialLinkSnapshot: String = "",
        forceHdd: Bool? = nil
    ) {
        self.id = id
        self.panKind = panKind
        self.fileName = fileName
        self.destinationPath = destinationPath
        self.initialUrl = initialUrl
        self.expectedSize = expectedSize
        self.sourceKey = sourceKey
        self.headers = headers
        self.maxConnections = max(1, min(ChunkSplitter.maxRealConcurrency, maxConnections))
        self.hddMaxConnections = max(1, hddMaxConnections)
        self.strictVerify = strictVerify
        self.useSystemProxy = useSystemProxy
        self.expectedMd5 = expectedMd5
        self.expectedSha1 = expectedSha1
        self.expectedSha256 = expectedSha256
        self.protocolMode = protocolMode
        self.memoryBufferBytes = max(0, memoryBufferBytes)
        self.initialLinkSnapshot = initialLinkSnapshot
        self.forceHdd = forceHdd
    }
}

/// Real-time progress snapshot emitted by `FusionDownloader`.
public struct DownloadProgressSnapshot: Sendable {
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let speedBps: Double
    public let peakSpeedBps: Int64
    public let activeConnections: Int
    public let targetConnections: Int
    public let laneProgress: [Double] // Up to 32 visual lane ratios [0...1] for LaneStripView
    public let displaySpeedBps: Double
    public let phase: String
    public let protocolLabel: String

    public init(
        downloadedBytes: Int64,
        totalBytes: Int64,
        speedBps: Double,
        peakSpeedBps: Int64,
        activeConnections: Int,
        targetConnections: Int,
        laneProgress: [Double] = [],
        displaySpeedBps: Double = 0,
        phase: String = "",
        protocolLabel: String = ""
    ) {
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.speedBps = speedBps
        self.peakSpeedBps = peakSpeedBps
        self.activeConnections = activeConnections
        self.targetConnections = targetConnections
        self.laneProgress = laneProgress
        self.displaySpeedBps = displaySpeedBps > 0 ? displaySpeedBps : speedBps
        self.phase = phase
        self.protocolLabel = protocolLabel
    }
}

public enum DownloadOutcome: Equatable, Sendable {
    case completed(totalBytes: Int64, peakBps: Int64, verifyDetail: String)
    case paused(downloadedBytes: Int64, totalBytes: Int64)
    case cancelled
    case failed(reason: String, stalled: Bool)
}

/// High-concurrency multi-connection Range download engine for macOS (v2.5.1 Scheme C).
///
/// Key invariants & upgrades:
/// - Adaptive HTTP/2 + HTTP/1.1 transport (`AdaptiveChunkTransport`) with zero extra probe requests
/// - Global token-bucket rate limiter (`GlobalRateLimiter`) + 2-second ring-buffer `BandwidthTracker`
/// - Systemic throttle detection (`AdaptiveThrottleDetector`), active worker eviction, and oversized chunk carving
/// - Full 99% tail-hang protection (adaptive endgame threshold, 0 B/s forced reconnect, 8 KB/16 KB tail refill
///   with `ChunkSplitAccounting.reconcile`, 0 B/s once-per-task link heal, low-speed/stall abort, `VerifyGuardRounds = 3`)
/// - Cooldown requeue without holding worker slots & single-flight `LinkRefreshCoordinator`
/// - Honest-flush 1-second `.geziresume` snapshots with CRC-32 + encrypted `linkSnapshot` + non-destructive archiving
/// - Watch-while-downloading playback priority, hole following, index boost, and range rescue
public final class FusionDownloader: @unchecked Sendable {
    public typealias LinkRefresher = @Sendable () async throws -> String
    public typealias ProgressHandler = @Sendable (DownloadProgressSnapshot) -> Void
    public typealias LogHandler = @Sendable (String) -> Void

    public static let verifyGuardRounds = 3
    private static let maxTransientRefreshPerChunk = 3
    private static let transientRefreshDelayNs: UInt64 = 500_000_000
    private static let maxSpeedReconnectsPerChunk = 8

    private let spec: DownloadJobSpec
    private let refreshLink: LinkRefresher?
    private let onProgress: ProgressHandler?
    private let onLog: LogHandler?

    private let controlLock = NSLock()
    private var _isPaused = false
    private var _isCancelled = false
    private var runningTask: Task<DownloadOutcome, Never>?
    private let pauseGate = PauseGate()

    // Live references to current attempt's coordinator & writer for playback / memory-cap controls
    private var activeCoordinator: Coordinator?
    private var activeWriter: SharedFileWriter?
    private var currentHeaders: [String: String]

    public init(
        spec: DownloadJobSpec,
        refreshLink: LinkRefresher? = nil,
        onProgress: ProgressHandler? = nil,
        onLog: LogHandler? = nil
    ) {
        self.spec = spec
        self.refreshLink = refreshLink
        self.onProgress = onProgress
        self.onLog = onLog
        self.currentHeaders = spec.headers
    }

    // MARK: - Task Controls

    public func pause() {
        let (t, coord, writer) = controlLock.withLock { () -> (Task<DownloadOutcome, Never>?, Coordinator?, SharedFileWriter?) in
            _isPaused = true
            return (runningTask, activeCoordinator, activeWriter)
        }
        pauseGate.pause()
        Task {
            await writer?.pauseWrites()
            await coord?.cancelAllInFlightForPause()
        }
        t?.cancel()
    }

    public func resume() {
        let writer = controlLock.withLock { () -> SharedFileWriter? in
            _isPaused = false
            return activeWriter
        }
        pauseGate.resume()
        Task {
            await writer?.resumeWrites()
        }
    }

    public func cancel() {
        let (t, coord) = controlLock.withLock { () -> (Task<DownloadOutcome, Never>?, Coordinator?) in
            _isCancelled = true
            return (runningTask, activeCoordinator)
        }
        pauseGate.resume()
        Task {
            await coord?.cancelAllInFlightForPause()
        }
        t?.cancel()
    }

    /// Updates memory write buffer cap while the download is running.
    public func setMemoryBufferBytes(_ bytes: Int64) {
        guard let writer = controlLock.withLock({ activeWriter }) else { return }
        Task {
            await writer.updateMaxBufferBytes(bytes)
        }
    }

    private var isPaused: Bool { controlLock.withLock { _isPaused } }
    private var isCancelled: Bool { controlLock.withLock { _isCancelled } }

    // MARK: - Streaming Playback Controls (Watch-While-Downloading)

    public func pointIndexAt(from: Int64, to: Int64) {
        guard let coord = controlLock.withLock({ activeCoordinator }) else { return }
        Task { await coord.pointIndexAt(from: from, to: to) }
    }

    public func setPlaybackFollow(anchor: Int64) {
        guard let coord = controlLock.withLock({ activeCoordinator }) else { return }
        Task { await coord.setPlaybackFollow(anchor: anchor) }
    }

    public func clearPlaybackFollow() {
        guard let coord = controlLock.withLock({ activeCoordinator }) else { return }
        Task { await coord.clearPlaybackFollow() }
    }

    public func nudgeChunkAt(offset: Int64) {
        guard let coord = controlLock.withLock({ activeCoordinator }) else { return }
        Task { await coord.nudgeChunkAt(offset: offset) }
    }

    public func markPlaybackConsumed(from: Int64, to: Int64) {
        guard let coord = controlLock.withLock({ activeCoordinator }) else { return }
        Task { await coord.markPlaybackConsumed(from: from, to: to) }
    }

    public func flushForPlayback(timeoutMs: Int = 3000) async -> Bool {
        guard let writer = controlLock.withLock({ activeWriter }) else { return false }
        return (try? await writer.flushAll(force: true, timeoutMs: timeoutMs)) ?? false
    }

    public func isRangeDownloaded(from: Int64, to: Int64) async -> Bool {
        if to < from { return true }
        let (coord, writer) = controlLock.withLock { (activeCoordinator, activeWriter) }
        if let writer, writer.ledger.covers(from: max(0, from), to: to) {
            return true
        }
        if let coord {
            return await coord.isRangeDownloaded(from: max(0, from), to: to)
        }
        return false
    }

    public func readableEndFrom(from: Int64, limit: Int64) async -> Int64 {
        let start = max(Int64(0), from)
        let (coord, writer) = controlLock.withLock { (activeCoordinator, activeWriter) }
        var best: Int64 = start - 1
        if let writer {
            best = max(best, writer.ledger.readableEnd(from: start, limit: limit))
        }
        if let coord {
            let chunkEnd = await coord.readableEndFrom(from: start, limit: limit)
            best = max(best, chunkEnd)
        }
        return best
    }

    public func rescueRange(from: Int64, to: Int64) {
        let (coord, writer) = controlLock.withLock { (activeCoordinator, activeWriter) }
        guard let coord, let writer else { return }
        Task { [self] in
            await self.performRescueRange(from: from, to: to, coordinator: coord, writer: writer)
        }
    }

    // MARK: - Main Run Loop

    /// Runs the download to a terminal state (completed / paused / cancelled / failed).
    /// Non-retryable failures (disk full, permission denied, length mismatch) return immediately.
    public func run() async -> DownloadOutcome {
        let task = Task<DownloadOutcome, Never> { [self] in
            let backoffs: [UInt64] = [3_000_000_000, 8_000_000_000]
            var lastError = "未知错误"
            var observedStall = false

            for attempt in 1...3 {
                if isCancelled {
                    cleanupCancelledFiles()
                    return .cancelled
                }
                if isPaused {
                    return currentPausedOutcome()
                }

                let outcome = await runSingleAttempt()
                switch outcome {
                case .completed, .paused, .cancelled:
                    return outcome
                case .failed(let reason, let stalled):
                    lastError = reason
                    if stalled { observedStall = true }
                    if isCancelled {
                        cleanupCancelledFiles()
                        return .cancelled
                    }
                    if isPaused {
                        return currentPausedOutcome()
                    }
                    if !RetryPolicy.isRetryableFailure(reason) {
                        onLog?("[\(spec.fileName)] 不可重试错误，停止重试：\(reason)")
                        return .failed(reason: reason, stalled: stalled)
                    }
                    onLog?("[\(spec.fileName)] 第 \(attempt)/3 次未完成：\(reason)")
                    if attempt < 3 {
                        let wait = backoffs[min(attempt - 1, backoffs.count - 1)]
                        try? await Task.sleep(nanoseconds: wait)
                    }
                }
            }
            return .failed(reason: lastError, stalled: observedStall)
        }

        controlLock.withLock { runningTask = task }
        let res = await task.value
        controlLock.withLock { runningTask = nil }
        return res
    }

    // MARK: - Adaptive Tail & Stall Formulas (v2.5.1)

    public static func endgameBytesFor(totalBytes: Int64) -> Int64 {
        guard totalBytes > 0 else { return 32 * 1024 * 1024 }
        let fivePct = totalBytes / 20
        return min(256 * 1024 * 1024, max(16 * 1024 * 1024, fivePct))
    }

    public static func stallAbortSecondsFor(totalBytes: Int64) -> Double {
        guard totalBytes > 0 else { return 360 }
        let gb = Double(totalBytes) / (1024.0 * 1024.0 * 1024.0)
        return min(360.0, max(120.0, 120.0 + gb * 6.0))
    }

    public static func lowSpeedAbortSecondsFor(totalBytes: Int64) -> Double {
        guard totalBytes > 0 else { return 180 }
        let gb = Double(totalBytes) / (1024.0 * 1024.0 * 1024.0)
        return min(180.0, max(60.0, 60.0 + gb * 30.0))
    }

    public static func zeroSpeedHealSecondsFor(totalBytes: Int64) -> Double {
        guard totalBytes > 0 else { return 30 }
        let gb = Double(totalBytes) / (1024.0 * 1024.0 * 1024.0)
        return min(60.0, max(15.0, 15.0 + gb * 15.0))
    }

    public static func maxRemainingSecondsFor(totalBytes: Int64) -> Double {
        guard totalBytes > 0 else { return 3600 }
        let mb = Double(totalBytes) / (1024.0 * 1024.0)
        return min(3600.0, max(900.0, mb * 30.0))
    }

    // MARK: - Helper Primitives (PauseGate, Single-Flight LinkRefreshCoordinator, Length Probe)

    private final class PauseGate: @unchecked Sendable {
        private let lock = NSLock()
        private var paused = false
        private var waiters: [CheckedContinuation<Void, Error>] = []

        var isPaused: Bool { lock.withLock { paused } }

        func pause() {
            lock.withLock { paused = true }
        }

        func resume() {
            let pending: [CheckedContinuation<Void, Error>] = lock.withLock {
                paused = false
                let list = waiters
                waiters.removeAll(keepingCapacity: true)
                return list
            }
            for c in pending { c.resume() }
        }

        func waitIfPaused() async throws {
            try Task.checkCancellation()
            guard isPaused else { return }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    lock.lock()
                    if !paused {
                        lock.unlock()
                        cont.resume()
                        return
                    }
                    waiters.append(cont)
                    lock.unlock()
                }
            } onCancel: {
                let pending: [CheckedContinuation<Void, Error>] = self.lock.withLock {
                    let list = self.waiters
                    self.waiters.removeAll(keepingCapacity: true)
                    return list
                }
                for c in pending { c.resume(throwing: CancellationError()) }
            }
        }
    }

    private actor LinkRefreshCoordinator {
        private let refresher: LinkRefresher?
        private var lastUrl: String?
        private var lastRefreshTime: Date = .distantPast
        private var inFlight: Task<String, Error>?

        init(refresher: LinkRefresher?) {
            self.refresher = refresher
        }

        /// Single-flight link refresh with 3-second result cache so concurrent 403/503s share one refresh call.
        func refresh(currentUrl: String, skipSameHost: Bool = false) async throws -> String? {
            guard let refresher else { return nil }

            let now = Date()
            if let cached = lastUrl, !cached.isEmpty,
               now.timeIntervalSince(lastRefreshTime) < 3.0 {
                if skipSameHost && Self.sameHost(cached, currentUrl) { return nil }
                return cached
            }

            if let running = inFlight {
                let url = try await running.value
                if skipSameHost && Self.sameHost(url, currentUrl) { return nil }
                return url
            }

            let task = Task<String, Error> {
                try await refresher()
            }
            inFlight = task
            do {
                let fresh = try await task.value
                inFlight = nil
                if !fresh.isEmpty {
                    lastUrl = fresh
                    lastRefreshTime = Date()
                    if skipSameHost && Self.sameHost(fresh, currentUrl) {
                        return nil
                    }
                    return fresh
                }
                return nil
            } catch {
                inFlight = nil
                throw error
            }
        }

        private static func sameHost(_ a: String, _ b: String) -> Bool {
            guard let ha = URL(string: a)?.host?.lowercased(),
                  let hb = URL(string: b)?.host?.lowercased(),
                  !ha.isEmpty else { return false }
            return ha == hb
        }
    }

    private enum FileLengthState {
        case ok(Int64)
        case missing
        case unreadable(String)
    }

    /// Probes on-disk file length with 3 retries (100ms, 150ms) to distinguish missing files from transient locks.
    private static func probeFileLengthStable(path: String) async -> FileLengthState {
        let fm = FileManager.default
        var lastErr = ""
        for attempt in 0..<3 {
            if !fm.fileExists(atPath: path) {
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: attempt == 0 ? 100_000_000 : 150_000_000)
                    continue
                }
                return .missing
            }
            do {
                let attrs = try fm.attributesOfItem(atPath: path)
                if let size = (attrs[.size] as? NSNumber)?.int64Value {
                    return .ok(size)
                }
            } catch {
                lastErr = error.localizedDescription
            }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: attempt == 0 ? 100_000_000 : 150_000_000)
            }
        }
        return .unreadable(lastErr)
    }

    // MARK: - Chunk & Coordinator State

    private final class ChunkState {
        let id: Int
        var start: Int64
        var end: Int64
        var position: Int64
        var inFlight: Bool = false
        var workerId: Int? = nil
        var cooldownUntil: Date = .distantPast
        var failoverCount: Int = 0
        var transientRefreshCount: Int = 0
        var speedReconnectCount: Int = 0
        var zeroSpeedWindows: Int = 0

        init(id: Int, start: Int64, end: Int64, position: Int64 = 0) {
            self.id = id
            self.start = start
            self.end = end
            self.position = position
        }

        var length: Int64 { end >= start ? (end - start + 1) : 0 }
        var remaining: Int64 { max(0, length - position) }
        var isDone: Bool { position >= length }
        var nextOffset: Int64 { start + position }

        func toResumeChunk() -> ResumeChunk {
            ResumeChunk(start: start, end: end, position: min(length, max(0, position)))
        }
    }

    private struct ActiveWorkerInfo {
        let chunkId: Int
        let task: Task<Error?, Never>
        var windowBytes: Int64
        var windowStart: Date
        var lastBps: Double
        var throttleEvicted: Bool = false
        var reconnectReason: String? = nil
    }

    private actor Coordinator {
        let taskId: String
        var chunks: [ChunkState] = []
        var nextChunkId: Int = 0
        var activeWorkers: [Int: ActiveWorkerInfo] = [:]
        var currentUrl: String
        var totalBytes: Int64
        var validator: String
        var sourceKey: String
        var totalDownloaded: Int64 = 0
        var peakBps: Int64 = 0
        var fatalError: String? = nil
        var stallAbortRequested: Bool = false
        var stallCount: Int = 0
        var phase: String = ""
        var protocolLabel: String = ""

        // Adaptive concurrency & throttle
        let maxWorkers: Int
        var adaptiveCap: Int
        let throttleDetector = AdaptiveThrottleDetector()
        var throttleActive: Bool = false

        // Stall / low-speed / 0 B/s self-heal watchdog
        var stallLastBytes: Int64 = -1
        var stallLastAdvance: Date = Date()
        var lowSpeedStart: Date? = nil
        var zeroSpeedSince: Date? = nil
        var zeroSpeedHealUsed: Bool = false

        // Resume snapshot tracking
        var lastResumeSignature: Int64 = 0
        var lastDisconnectLogTime: Date = .distantPast

        // Playback priority state
        var playbackFollow: Bool = false
        var playbackAnchor: Int64 = 0
        var playbackFollowSince: Date = .distantPast
        var playbackIndexStart: Int64 = -1
        var playbackIndexEnd: Int64 = -1
        var playbackIndexTime: Date = .distantPast
        var consumedRanges: [(Int64, Int64)] = []
        var rescueRunning: Int = 0
        var lastRescueOffset: Int64 = -1
        var lastRescueTime: Date = .distantPast

        init(
            taskId: String,
            url: String,
            totalBytes: Int64,
            validator: String,
            sourceKey: String,
            initialChunks: [ResumeChunk],
            maxWorkers: Int,
            initialProtocol: String
        ) {
            self.taskId = taskId
            self.currentUrl = url
            self.totalBytes = totalBytes
            self.validator = validator
            self.sourceKey = sourceKey
            self.maxWorkers = max(1, maxWorkers)
            self.adaptiveCap = max(1, maxWorkers)
            self.protocolLabel = initialProtocol

            for c in initialChunks {
                let st = ChunkState(id: nextChunkId, start: c.start, end: c.end, position: c.position)
                nextChunkId += 1
                chunks.append(st)
                totalDownloaded += min(st.length, max(0, st.position))
            }
        }

        func setPhase(_ p: String) { phase = p }
        func getPhase() -> String { phase }
        func setProtocolLabel(_ p: String) { if !p.isEmpty { protocolLabel = p } }
        func getProtocolLabel() -> String { protocolLabel }
        func getUrl() -> String { currentUrl }
        func setUrl(_ u: String) { if !u.isEmpty { currentUrl = u } }
        func getAdaptiveCap() -> Int { adaptiveCap }

        func isWorkerAllowed(_ workerId: Int) -> Bool {
            workerId < adaptiveCap
        }

        /// Claims the next ready chunk, honoring playback follow/index priorities and skipping chunks in cooldown.
        /// If no ready pending chunk exists, attempts dynamic tail refill (down to 8 KB in endgame / 16 KB normal)
        /// using `ChunkSplitAccounting.reconcile`.
        func claimNextChunk(workerId: Int) -> (chunkId: Int, start: Int64, end: Int64, nextOffset: Int64, cooldownWait: TimeInterval)? {
            let now = Date()

            // 1) Find priority window if playback follow or index priority is active
            let priorityWindow = currentPriorityWindow(now: now)
            if let win = priorityWindow {
                var bestPriority: ChunkState?
                for c in chunks where !c.isDone && !c.inFlight && c.cooldownUntil <= now {
                    if c.end >= win.start && c.start <= win.end {
                        if bestPriority == nil || c.start < bestPriority!.start {
                            bestPriority = c
                        }
                    }
                }
                if let c = bestPriority {
                    c.inFlight = true
                    c.workerId = workerId
                    return (c.id, c.start, c.end, c.nextOffset, 0)
                }
            }

            // 2) Normal FIFO: first ready unfinished chunk not in cooldown
            if let c = chunks.first(where: { !$0.isDone && !$0.inFlight && $0.cooldownUntil <= now }) {
                c.inFlight = true
                c.workerId = workerId
                return (c.id, c.start, c.end, c.nextOffset, 0)
            }

            // 3) Tail refill / work-stealing: split largest active chunk (down to 8 KB in endgame / 16 KB normal)
            let remainingTotal = max(Int64(0), totalBytes - totalDownloaded)
            let endgameNow = remainingTotal > 0 && remainingTotal <= FusionDownloader.endgameBytesFor(totalBytes: totalBytes)
            let minSplitBytes: Int64 = endgameNow ? (8 * 1024) : (16 * 1024)

            var candidate: ChunkState?
            var bestRem: Int64 = 0
            for c in chunks where !c.isDone && c.remaining >= minSplitBytes * 2 {
                if c.remaining > bestRem {
                    bestRem = c.remaining
                    candidate = c
                }
            }
            if let target = candidate {
                let half = target.remaining / 2
                let splitPoint = target.nextOffset + half
                if splitPoint > target.nextOffset && splitPoint <= target.end {
                    let oldEnd = target.end
                    let newEnd = splitPoint - 1
                    let oldPos = target.position
                    let reconciled = ChunkSplitAccounting.reconcile(start: target.start, position: oldPos, newEnd: newEnd)
                    target.end = newEnd
                    target.position = reconciled.newPosition

                    let newChunk = ChunkState(
                        id: nextChunkId,
                        start: splitPoint,
                        end: oldEnd,
                        position: min(oldEnd - splitPoint + 1, reconciled.carriedBytes)
                    )
                    nextChunkId += 1
                    newChunk.inFlight = true
                    newChunk.workerId = workerId
                    chunks.append(newChunk)
                    return (newChunk.id, newChunk.start, newChunk.end, newChunk.nextOffset, 0)
                }
            }

            // 4) If unfinished chunks exist only in cooldown, report earliest cooldown wait
            var earliestWait: TimeInterval = 0
            for c in chunks where !c.isDone && !c.inFlight && c.cooldownUntil > now {
                let w = c.cooldownUntil.timeIntervalSince(now)
                if earliestWait == 0 || w < earliestWait {
                    earliestWait = w
                }
            }
            if earliestWait > 0 {
                return (-1, 0, -1, 0, min(0.25, earliestWait))
            }
            return nil
        }

        func registerWorkerTask(workerId: Int, chunkId: Int, task: Task<Error?, Never>) {
            activeWorkers[workerId] = ActiveWorkerInfo(
                chunkId: chunkId,
                task: task,
                windowBytes: 0,
                windowStart: Date(),
                lastBps: 0
            )
        }

        func wasThrottleEvicted(workerId: Int) -> Bool {
            activeWorkers[workerId]?.throttleEvicted ?? false
        }

        func reconnectReason(workerId: Int) -> String? {
            activeWorkers[workerId]?.reconnectReason
        }

        /// Records written bytes for a chunk (clamped against dynamic `end` trims from work-stealing).
        func recordProgress(chunkId: Int, workerId: Int, proposedCount: Int64) -> (accepted: Int64, finished: Bool) {
            guard let c = chunks.first(where: { $0.id == chunkId }) else {
                return (0, true)
            }
            let remaining = c.remaining
            let accepted = min(remaining, max(0, proposedCount))
            c.position += accepted
            c.zeroSpeedWindows = 0
            totalDownloaded += accepted
            if var w = activeWorkers[workerId] {
                w.windowBytes += accepted
                activeWorkers[workerId] = w
            }
            return (accepted, c.isDone)
        }

        /// Releases a chunk cleanly, optionally applying non-blocking cooldown backoff (`cooldownSec`).
        func releaseChunk(chunkId: Int, workerId: Int, cooldownSec: TimeInterval = 0, incrementFailover: Bool = false) {
            if let c = chunks.first(where: { $0.id == chunkId }) {
                if c.workerId == workerId {
                    c.inFlight = false
                    c.workerId = nil
                }
                if incrementFailover {
                    c.failoverCount += 1
                } else if c.isDone {
                    c.failoverCount = 0
                }
                if cooldownSec > 0 && !c.isDone {
                    c.cooldownUntil = Date().addingTimeInterval(cooldownSec)
                }
            }
            activeWorkers.removeValue(forKey: workerId)
        }

        func nextBackoffSeconds(chunkId: Int) -> TimeInterval {
            guard let c = chunks.first(where: { $0.id == chunkId }) else { return 0.2 }
            let attempt = min(8, max(0, c.failoverCount))
            let baseMs: Double = min(8000.0, 150.0 * pow(2.0, Double(attempt)))
            // Deterministic jitter up to +25% based on chunk id
            let jitterFrac = Double((chunkId &* 31 + 17) % 26) / 100.0
            return (baseMs * (1.0 + jitterFrac)) / 1000.0
        }

        func tryConsumeTransientRefresh(chunkId: Int) -> Bool {
            guard let c = chunks.first(where: { $0.id == chunkId }) else { return false }
            guard c.transientRefreshCount < FusionDownloader.maxTransientRefreshPerChunk else { return false }
            c.transientRefreshCount += 1
            return true
        }

        func cancelAllInFlightForPause() {
            for (_, info) in activeWorkers {
                info.task.cancel()
            }
        }

        func reconnectAllActive(reason: String) -> Int {
            var count = 0
            for (wid, var info) in activeWorkers {
                info.reconnectReason = reason
                activeWorkers[wid] = info
                info.task.cancel()
                count += 1
            }
            return count
        }

        func isAllDone() -> Bool {
            !chunks.isEmpty && chunks.allSatisfy(\.isDone)
        }

        func hasPendingOrInFlight() -> Bool {
            chunks.contains { !$0.isDone }
        }

        func setFatalError(_ msg: String) {
            if fatalError == nil { fatalError = msg }
        }

        func getFatalError() -> String? { fatalError }

        func isStallAborted() -> Bool { stallAbortRequested }

        func shouldLogDisconnectNow() -> Bool {
            let now = Date()
            if now.timeIntervalSince(lastDisconnectLogTime) >= 5.0 {
                lastDisconnectLogTime = now
                return true
            }
            return false
        }

        // MARK: - Watchdog, Throttle Detector & Snapshot Tick

        struct WatchdogActions {
            var snapshot: DownloadProgressSnapshot
            var logs: [String] = []
            var triggerZeroSpeedHeal: Bool = false
            var triggerStallAbort: Bool = false
        }

        func tickWatchdogAndSnapshot(
            instantBps: Double,
            smoothedBps: Double,
            isPaused: Bool
        ) -> WatchdogActions {
            let now = Date()
            let effectiveBps = smoothedBps > 0 ? smoothedBps : instantBps
            if Int64(effectiveBps) > peakBps {
                peakBps = Int64(effectiveBps)
            }

            var logs: [String] = []
            var triggerZeroHeal = false
            var triggerStallAbort = false

            // 1) Sample per-worker speeds every 2s
            var sampledSpeeds: [Double] = []
            var workerSamples: [(wid: Int, chunkId: Int, bps: Double)] = []
            for (wid, var info) in activeWorkers {
                let dt = now.timeIntervalSince(info.windowStart)
                if dt >= 2.0 {
                    let bps = Double(info.windowBytes) / dt
                    info.lastBps = bps
                    info.windowBytes = 0
                    info.windowStart = now
                    activeWorkers[wid] = info
                    sampledSpeeds.append(bps)
                    workerSamples.append((wid, info.chunkId, bps))
                }
            }

            let remainingTotal = max(Int64(0), totalBytes - totalDownloaded)
            let endgameNow = remainingTotal > 0 && remainingTotal <= FusionDownloader.endgameBytesFor(totalBytes: totalBytes)

            // 2) Evaluate peer-median slow floor + 0 B/s forced reconnect + AdaptiveThrottleDetector
            if !isPaused && phase.isEmpty && !workerSamples.isEmpty {
                let med = SlowWatchdog.median(sampledSpeeds)
                let dynFloor = SlowWatchdog.dynamicFloorFromMedian(medianBps: med, ratio: 0.5)
                let floorBps = SlowWatchdog.effectiveFloor(dynamicFloor: dynFloor, absoluteFloor: 8192)
                let slowCount = workerSamples.filter { Int64($0.bps) < floorBps }.count

                let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
                let eval = throttleDetector.evaluate(
                    totalBps: effectiveBps,
                    sampled: workerSamples.count,
                    slowCount: slowCount,
                    active: activeWorkers.count,
                    nowMs: nowMs,
                    holdMs: 8_000
                )

                if throttleDetector.active {
                    if !throttleActive {
                        throttleActive = true
                        let nextCap = AdaptiveTuning.halveDown(current: adaptiveCap)
                        adaptiveCap = max(1, nextCap)
                        AdaptiveChunkTransport.shared.beginThrottle(streamCap: adaptiveCap, taskId: taskId)
                        if eval.newlyLogged {
                            logs.append("[限速] 检测到服务端整体限速（当前 \(FormatUtil.speed(effectiveBps))），并发临时下调至 \(adaptiveCap)")
                        }
                    } else if adaptiveCap > 1 && slowCount * 4 >= workerSamples.count * 3 {
                        let nextCap = AdaptiveTuning.halveDown(current: adaptiveCap)
                        if nextCap < adaptiveCap {
                            adaptiveCap = nextCap
                            AdaptiveChunkTransport.shared.updateThrottleTarget(streamCap: adaptiveCap, taskId: taskId)
                        }
                    }

                    // Active worker eviction for excess workers >= adaptiveCap
                    for (wid, var info) in activeWorkers where wid >= adaptiveCap {
                        info.throttleEvicted = true
                        activeWorkers[wid] = info
                        info.task.cancel()
                    }

                    // Shrink oversized active chunks (> 2 MB -> carve into 1 MB tails)
                    carveOversizedChunksDuringThrottle()
                } else if throttleActive {
                    throttleActive = false
                    adaptiveCap = maxWorkers
                    AdaptiveChunkTransport.shared.endThrottle(restoreStreamCap: maxWorkers, taskId: taskId)
                    if throttleDetector.clearLogged() {
                        logs.append("[限速] 服务端限速已解除，并发恢复至 \(adaptiveCap)")
                    }
                }

                // Per-worker slow / 0 B/s reconnect (NEVER skip 0 B/s when median == 0!)
                let costMs = endgameNow ? SlowWatchdog.endgameReconnectCostMs : SlowWatchdog.reconnectCostMs
                for sample in workerSamples {
                    guard let c = chunks.first(where: { $0.id == sample.chunkId }), !c.isDone else { continue }
                    guard c.speedReconnectCount < FusionDownloader.maxSpeedReconnectsPerChunk else { continue }

                    if sample.bps <= 0 {
                        c.zeroSpeedWindows += 1
                        // 2 consecutive 0 B/s windows (~4s) -> forced reconnect regardless of median or throttle
                        if c.zeroSpeedWindows >= 2 {
                            c.zeroSpeedWindows = 0
                            c.speedReconnectCount += 1
                            stallCount += 1
                            if var info = activeWorkers[sample.wid] {
                                info.reconnectReason = "0 B/s 强制重连"
                                activeWorkers[sample.wid] = info
                                info.task.cancel()
                            }
                        }
                    } else {
                        c.zeroSpeedWindows = 0
                        guard !eval.throttled, workerSamples.count >= SlowWatchdog.minMedianSamples else { continue }
                        if Int64(sample.bps) < floorBps &&
                            SlowWatchdog.shouldReconnect(bps: sample.bps, remainingBytes: c.remaining, costMs: costMs) &&
                            SpeedReconnectGovernor.shared.tryAcquire(taskId: taskId) {
                            c.speedReconnectCount += 1
                            stallCount += 1
                            if var info = activeWorkers[sample.wid] {
                                info.reconnectReason = "慢连接重连"
                                activeWorkers[sample.wid] = info
                                info.task.cancel()
                            }
                        }
                    }
                }
            }

            // 3) Artifact-level stall / 0 B/s heal / tail low-speed watchdog (exempt when paused or in phase)
            if isPaused || !phase.isEmpty || totalBytes <= 0 {
                stallLastBytes = -1
                lowSpeedStart = nil
                zeroSpeedSince = nil
            } else {
                let done = totalDownloaded
                if stallLastBytes < 0 {
                    stallLastBytes = done
                    stallLastAdvance = now
                    lowSpeedStart = nil
                    zeroSpeedSince = nil
                } else if done > stallLastBytes {
                    let dt = max(0.001, now.timeIntervalSince(stallLastAdvance))
                    let advanceBps = Double(done - stallLastBytes) / dt
                    let maxRemainSec = FusionDownloader.maxRemainingSecondsFor(totalBytes: totalBytes)
                    let eta = advanceBps > 0 ? (Double(remainingTotal) / advanceBps) : Double.infinity
                    let severeSlow = !endgameNow && advanceBps > 0 && advanceBps < 1024 && eta > maxRemainSec

                    if remainingTotal > 0 && (endgameNow || severeSlow) && eta > maxRemainSec {
                        let needSec = endgameNow
                            ? FusionDownloader.lowSpeedAbortSecondsFor(totalBytes: totalBytes)
                            : max(120.0, FusionDownloader.lowSpeedAbortSecondsFor(totalBytes: totalBytes) * 2.0)
                        if let start = lowSpeedStart {
                            if now.timeIntervalSince(start) >= needSec {
                                stallAbortRequested = true
                                triggerStallAbort = true
                                logs.append("低速中止：\(endgameNow ? "收尾阶段" : "极端低速")预计仍需 \(Int(eta)) 秒（速度 \(FormatUtil.speed(advanceBps))），已保留进度准备重新取链")
                            }
                        } else {
                            lowSpeedStart = now
                        }
                    } else {
                        lowSpeedStart = nil
                    }
                    stallLastBytes = done
                    stallLastAdvance = now
                    zeroSpeedSince = nil
                } else if remainingTotal > 0 {
                    // 0 B/s progress
                    if zeroSpeedSince == nil { zeroSpeedSince = now }
                    let healSec = FusionDownloader.zeroSpeedHealSecondsFor(totalBytes: totalBytes)
                    if !zeroSpeedHealUsed, let zSince = zeroSpeedSince, now.timeIntervalSince(zSince) >= healSec {
                        zeroSpeedHealUsed = true
                        triggerZeroHeal = true
                    }

                    let stallSec = FusionDownloader.stallAbortSecondsFor(totalBytes: totalBytes)
                    if now.timeIntervalSince(stallLastAdvance) >= stallSec {
                        stallAbortRequested = true
                        triggerStallAbort = true
                        logs.append("停滞中止：连续 \(Int(stallSec)) 秒无任何字节落盘（已完成 \(FormatUtil.bytes(done)) / \(FormatUtil.bytes(totalBytes))），已保留进度")
                    }
                }
            }

            let sortedChunks = chunks.sorted { $0.start < $1.start }
            let lanes = buildLaneRatios(chunks: sortedChunks, buckets: 32)
            let snap = DownloadProgressSnapshot(
                downloadedBytes: min(totalBytes, totalDownloaded),
                totalBytes: totalBytes,
                speedBps: instantBps,
                peakSpeedBps: peakBps,
                activeConnections: activeWorkers.count,
                targetConnections: adaptiveCap,
                laneProgress: lanes,
                displaySpeedBps: smoothedBps > 0 ? smoothedBps : instantBps,
                phase: phase,
                protocolLabel: protocolLabel
            )

            return WatchdogActions(
                snapshot: snap,
                logs: logs,
                triggerZeroSpeedHeal: triggerZeroHeal,
                triggerStallAbort: triggerStallAbort
            )
        }

        private func carveOversizedChunksDuringThrottle() {
            let threshold: Int64 = 2 * 1024 * 1024
            let sliceSize: Int64 = 1 * 1024 * 1024
            var carved: [ChunkState] = []

            for c in chunks where !c.isDone && c.inFlight && c.remaining > threshold {
                let keepEnd = c.nextOffset + sliceSize - 1
                guard keepEnd < c.end else { continue }
                let oldEnd = c.end
                let reconciled = ChunkSplitAccounting.reconcile(start: c.start, position: c.position, newEnd: keepEnd)
                c.end = keepEnd
                c.position = reconciled.newPosition

                var cursor = keepEnd + 1
                var carried = reconciled.carriedBytes
                while cursor <= oldEnd {
                    let e = min(oldEnd, cursor + sliceSize - 1)
                    let segLen = e - cursor + 1
                    let pos = min(segLen, carried)
                    carried = max(0, carried - pos)
                    let tail = ChunkState(id: nextChunkId, start: cursor, end: e, position: pos)
                    nextChunkId += 1
                    carved.append(tail)
                    cursor = e + 1
                }
            }
            if !carved.isEmpty {
                chunks.append(contentsOf: carved)
            }
        }

        private func buildLaneRatios(chunks: [ChunkState], buckets: Int) -> [Double] {
            guard totalBytes > 0, buckets > 0 else { return [] }
            let bucketSize = Double(totalBytes) / Double(buckets)
            var filled = [Double](repeating: 0, count: buckets)
            for c in chunks where c.position > 0 {
                let doneStart = Double(c.start)
                let doneEnd = Double(c.start + c.position)
                let firstIdx = max(0, min(buckets - 1, Int(doneStart / bucketSize)))
                let lastIdx = max(0, min(buckets - 1, Int((doneEnd - 1) / bucketSize)))
                for idx in firstIdx...lastIdx {
                    let bStart = Double(idx) * bucketSize
                    let bEnd = bStart + bucketSize
                    let overlap = max(0, min(doneEnd, bEnd) - max(doneStart, bStart))
                    filled[idx] += overlap
                }
            }
            return filled.map { min(1.0, max(0.0, $0 / max(1.0, bucketSize))) }
        }

        // MARK: - Honest-Flush Resume Capture

        func captureResumeState(headers: [String: String], finalSave: Bool) -> (state: ResumeState, signature: Int64)? {
            let sorted = chunks.sorted { $0.start < $1.start }
            guard !sorted.isEmpty else { return nil }

            var sig: Int64 = 17
            var resumeChunks: [ResumeChunk] = []
            resumeChunks.reserveCapacity(sorted.count)
            var doneBytes: Int64 = 0

            for c in sorted {
                let rc = c.toResumeChunk()
                resumeChunks.append(rc)
                doneBytes += rc.position
                sig = sig &* 31 &+ rc.start &+ rc.end &+ rc.position
            }

            if !finalSave && sig != 0 && sig == lastResumeSignature {
                return nil
            }

            let diag = "chunks=\(resumeChunks.count);done=\(doneBytes >> 20)MB;total=\(totalBytes >> 20)MB;proto=\(protocolLabel)"
            let snap = LinkSnapshot.pack(url: currentUrl, headers: headers)
            var state = ResumeState(
                totalBytes: totalBytes,
                validator: validator,
                sourceKey: sourceKey,
                savedAtUtc: Date(),
                chunks: resumeChunks,
                diagnostics: diag,
                linkSnapshot: snap
            )
            if !state.isUsable() {
                state.normalizeGaps()
            }
            guard state.isUsable() else { return nil }
            return (state, sig)
        }

        func markResumeSaved(signature: Int64) {
            lastResumeSignature = signature
        }

        // MARK: - Streaming Playback Support

        func pointIndexAt(from: Int64, to: Int64) {
            let s = max(Int64(0), from)
            guard to >= s else { return }
            playbackIndexStart = s
            playbackIndexEnd = totalBytes > 0 ? min(totalBytes - 1, to) : to
            playbackIndexTime = Date()
        }

        func setPlaybackFollow(anchor: Int64) {
            playbackAnchor = max(Int64(0), anchor)
            playbackFollowSince = Date()
            playbackFollow = true
        }

        func clearPlaybackFollow() {
            playbackFollow = false
        }

        func markPlaybackConsumed(from: Int64, to: Int64) {
            guard to >= from else { return }
            consumedRanges.append((from, to))
            if consumedRanges.count > 64 {
                consumedRanges.removeFirst(consumedRanges.count - 64)
            }
        }

        func nudgeChunkAt(offset: Int64) {
            guard let c = chunks.first(where: { !$0.isDone && $0.start <= offset && offset <= $0.end }) else { return }
            if let wid = c.workerId, var info = activeWorkers[wid] {
                info.reconnectReason = "播放器催促重连"
                activeWorkers[wid] = info
                info.task.cancel()
            }
            c.cooldownUntil = .distantPast
        }

        func isRangeDownloaded(from: Int64, to: Int64) -> Bool {
            if to < from { return true }
            var covered = max(Int64(0), from)
            let sorted = chunks.sorted { $0.start < $1.start }
            for c in sorted {
                if c.end < covered { continue }
                if c.start > covered { return false }
                let doneEnd = c.start + c.position - 1
                if doneEnd < covered { return false }
                covered = doneEnd + 1
                if covered > to { return true }
            }
            return covered > to
        }

        func readableEndFrom(from: Int64, limit: Int64) -> Int64 {
            let start = max(Int64(0), from)
            let maxEnd = totalBytes > 0 ? min(start + max(0, limit), totalBytes - 1) : (start + max(0, limit))
            var covered = start
            let sorted = chunks.sorted { $0.start < $1.start }
            for c in sorted {
                if c.end < covered { continue }
                if c.start > covered { break }
                let doneEnd = c.start + c.position - 1
                if doneEnd < covered { break }
                covered = min(maxEnd + 1, doneEnd + 1)
                if covered > maxEnd { break }
            }
            return covered - 1
        }

        func syncChunkPositions(from ledger: ChunkWriteLedger) {
            for c in chunks where !c.isDone {
                if ledger.covers(from: c.start, to: c.end) {
                    let add = c.remaining
                    c.position = c.length
                    totalDownloaded += add
                }
            }
        }

        func tryAcquireRescue(offset: Int64) -> Bool {
            let now = Date()
            if lastRescueOffset == offset && now.timeIntervalSince(lastRescueTime) < 1.5 {
                return false
            }
            guard rescueRunning < 2 else { return false }
            rescueRunning += 1
            lastRescueOffset = offset
            lastRescueTime = now
            return true
        }

        func releaseRescue() {
            rescueRunning = max(0, rescueRunning - 1)
        }

        private func currentPriorityWindow(now: Date) -> (start: Int64, end: Int64)? {
            // Index priority window (active for 300s)
            if playbackIndexStart >= 0 && playbackIndexEnd >= playbackIndexStart &&
                now.timeIntervalSince(playbackIndexTime) <= 300 {
                return (playbackIndexStart, playbackIndexEnd)
            }
            guard playbackFollow else { return nil }
            let firstHole = chunks
                .filter { !$0.isDone && $0.end >= playbackAnchor }
                .min { $0.start < $1.start }
            guard let hole = firstHole else { return nil }
            let fullWindow: Int64 = 24 * 1024 * 1024
            let degradedWindow: Int64 = 4 * 1024 * 1024
            var winBytes = now.timeIntervalSince(playbackFollowSince) < 120 ? fullWindow : degradedWindow
            if hole.length > 0 {
                winBytes = min(winBytes, hole.length * 16)
            }
            let end = totalBytes > 0 ? min(totalBytes - 1, hole.start + winBytes - 1) : (hole.start + winBytes - 1)
            return (hole.start, end)
        }
    }

    // MARK: - Single Attempt Execution

    private func runSingleAttempt() async -> DownloadOutcome {
        let taskId = spec.id.uuidString
        let effectiveProtocolMode: PanProtocolMode = spec.protocolMode != .auto
            ? spec.protocolMode
            : PanProtocolPolicy.mode(for: spec.panKind)

        // Ensure AdaptiveChunkTransport & SpeedReconnectGovernor state are always released on exit
        defer {
            AdaptiveChunkTransport.shared.forgetTask(taskId)
            SpeedReconnectGovernor.shared.forget(taskId: taskId)
            controlLock.withLock {
                activeCoordinator = nil
                activeWriter = nil
            }
        }

        // Resolve initial URL & headers (fallback to LinkSnapshot if initialUrl is empty)
        let existingResume = FileResumeStore.load(for: spec.destinationPath)
        var activeUrl = spec.initialUrl
        var effectiveHeaders = spec.headers
        if activeUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let snapSource = !spec.initialLinkSnapshot.isEmpty
                ? spec.initialLinkSnapshot
                : (existingResume?.linkSnapshot ?? "")
            if let unpacked = LinkSnapshot.unpack(snapSource) {
                activeUrl = unpacked.url
                if effectiveHeaders.isEmpty {
                    effectiveHeaders = unpacked.toHeaders()
                }
            }
        }
        controlLock.withLock { currentHeaders = effectiveHeaders }

        guard !activeUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed(reason: "无效下载地址（直链为空）", stalled: false)
        }

        // Wait if paused before probing
        do {
            try await pauseGate.waitIfPaused()
        } catch {
            return isCancelled ? .cancelled : currentPausedOutcome()
        }

        let linkCoordinator = LinkRefreshCoordinator(refresher: refreshLink)
        let rangeDowngradeGate = RangeDowngradeGate()

        // 1) Preflight probe (discover final URL, exact size, range support, validator, negotiated protocol)
        let probe: PreflightInfo
        do {
            probe = try await HttpRangeTransport.preflightProbe(
                url: activeUrl,
                headers: effectiveHeaders,
                useSystemProxy: spec.useSystemProxy
            )
            activeUrl = probe.finalUrl
        } catch let err as RangeTransportError where err.needsLinkRefresh {
            if let fresh = try? await linkCoordinator.refresh(currentUrl: activeUrl), !fresh.isEmpty {
                activeUrl = fresh
                do {
                    probe = try await HttpRangeTransport.preflightProbe(
                        url: activeUrl,
                        headers: effectiveHeaders,
                        useSystemProxy: spec.useSystemProxy
                    )
                    activeUrl = probe.finalUrl
                } catch {
                    return .failed(reason: error.localizedDescription, stalled: false)
                }
            } else {
                return .failed(reason: err.localizedDescription, stalled: false)
            }
        } catch is CancellationError {
            return isCancelled ? .cancelled : currentPausedOutcome()
        } catch {
            return .failed(reason: error.localizedDescription, stalled: false)
        }

        // Seed host protocol directly from PreflightInfo (zero extra probe requests!)
        AdaptiveChunkTransport.shared.seedProtocol(
            url: activeUrl,
            useSystemProxy: spec.useSystemProxy,
            protocolMode: effectiveProtocolMode,
            negotiatedProtocol: probe.negotiatedProtocol
        )

        let totalBytes = probe.totalBytes > 0 ? probe.totalBytes : spec.expectedSize
        let isHdd = spec.forceHdd ?? DiskMedia.treatsAsHdd(forPath: spec.destinationPath)

        // Fallback for unknown-size or non-Range streams
        if !probe.supportsRange || totalBytes <= 0 {
            return await runSequentialFallback(url: activeUrl, expectedSize: totalBytes, isHdd: isHdd, headers: effectiveHeaders)
        }

        // 2) Evaluate existing .geziresume (non-destructively archive stale resume files!)
        let fileExists = FileManager.default.fileExists(atPath: spec.destinationPath)
        let usableExisting: ResumeState? = {
            guard let st = existingResume else { return nil }
            if fileExists && ResumeGuard.dataFileMatchesResume(state: st, path: spec.destinationPath) {
                return st
            }
            return nil
        }()

        let decision = ResumePolicy.evaluate(
            existing: usableExisting,
            expectedTotalBytes: totalBytes,
            expectedValidator: probe.validator,
            expectedSourceKey: spec.sourceKey
        )

        var targetConns = spec.maxConnections
        if isHdd {
            targetConns = min(targetConns, spec.hddMaxConnections)
        }
        targetConns = ChunkSplitter.usefulConcurrency(totalBytes: totalBytes, requested: targetConns)

        let initialChunks: [ResumeChunk]
        let isResume: Bool
        switch decision {
        case .resume(let st, let validatorChanged):
            initialChunks = st.chunks
            isResume = true
            if validatorChanged {
                onLog?("[\(spec.fileName)] 远端 ETag/校验标识已变化，但源文件指纹一致，保留续传进度")
            }
            onLog?("[\(spec.fileName)] 命中续传记录：已下 \(FormatUtil.bytes(st.downloadedBytes)) / \(FormatUtil.bytes(totalBytes))")
        case .restart(let reason):
            if existingResume != nil {
                FileResumeStore.archive(for: spec.destinationPath, reason: reason)
                onLog?("[\(spec.fileName)] 旧续传记录已归档保留（\(reason)）")
            }
            initialChunks = Self.buildInitialChunks(totalBytes: totalBytes, workers: targetConns)
            isResume = false
        }

        // 3) Pre-download disk space check before ftruncate
        let alreadyAllocated: Int64 = {
            guard isResume,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: spec.destinationPath),
                  let sz = (attrs[.size] as? NSNumber)?.int64Value else { return 0 }
            return sz
        }()
        let requiredBytes = DownloadSizing.requiredDiskBytes(fileBytes: totalBytes, alreadyAllocated: alreadyAllocated)
        let spaceCheck = DiskSpaceChecker.checkSpace(forPath: spec.destinationPath, requiredBytes: requiredBytes)
        if !spaceCheck.ok {
            let availStr = spaceCheck.available.map { FormatUtil.bytes($0) } ?? "未知"
            return .failed(
                reason: "磁盘空间不足：需要 \(FormatUtil.bytes(spaceCheck.required))，可用 \(availStr)",
                stalled: false
            )
        }

        // 4) Open shared file writer
        let writer: SharedFileWriter
        do {
            writer = try SharedFileWriter(
                path: spec.destinationPath,
                totalBytes: totalBytes,
                isResume: isResume,
                isHdd: isHdd,
                maxBufferBytes: spec.memoryBufferBytes
            )
        } catch {
            return .failed(reason: error.localizedDescription, stalled: false)
        }

        // Pre-seed writer ledger with already-completed ranges on resume for playback readiness
        if isResume {
            for c in initialChunks where c.position > 0 {
                writer.ledger.record(position: c.start, length: c.position)
            }
        }

        let initialProto = AdaptiveChunkTransport.shared.protocolLabel(
            for: activeUrl,
            useSystemProxy: spec.useSystemProxy,
            protocolMode: effectiveProtocolMode
        )

        let coordinator = Coordinator(
            taskId: taskId,
            url: activeUrl,
            totalBytes: totalBytes,
            validator: probe.validator,
            sourceKey: spec.sourceKey,
            initialChunks: initialChunks,
            maxWorkers: targetConns,
            initialProtocol: initialProto.isEmpty ? probe.negotiatedProtocol : initialProto
        )

        controlLock.withLock {
            activeCoordinator = coordinator
            activeWriter = writer
        }

        // Forward transport logs if not yet hooked
        if AdaptiveChunkTransport.log == nil, let logCb = onLog {
            AdaptiveChunkTransport.log = logCb
        }
        AdaptiveChunkTransport.shared.setPoolCount(1, taskId: taskId)
        AdaptiveChunkTransport.shared.setTargetStreams(targetConns, taskId: taskId)

        let bandwidth = BandwidthTracker()

        // Save initial resume snapshot
        if let initialSnap = await coordinator.captureResumeState(headers: effectiveHeaders, finalSave: true) {
            FileResumeStore.save(initialSnap.state, for: spec.destinationPath)
            await coordinator.markResumeSaved(signature: initialSnap.signature)
        }

        // 5) Optional background MP4 tail moov prefetch (30s initial + 60s retry) for watch-while-downloading
        let moovTask: Task<Void, Never>? = (!isResume && Mp4Moov.looksLikeMp4(spec.fileName) && totalBytes > Int64(Mp4Moov.headProbeBytes))
            ? Task { [self] in
                await self.prefetchMp4Moov(url: activeUrl, totalBytes: totalBytes, headers: effectiveHeaders, writer: writer)
            }
            : nil

        // 6) Progress + Watchdog + Honest-Flush 1s Resume Snapshot Ticker
        let tickerTask = Task { [self] in
            var tickIndex = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { break }
                tickIndex += 1

                let instBps = bandwidth.instantBps()
                let smoothBps = bandwidth.smoothedBps()
                let actions = await coordinator.tickWatchdogAndSnapshot(
                    instantBps: instBps,
                    smoothedBps: smoothBps,
                    isPaused: self.isPaused
                )
                for msg in actions.logs {
                    self.onLog?("[\(self.spec.fileName)] \(msg)")
                }
                self.onProgress?(actions.snapshot)

                if actions.triggerZeroSpeedHeal {
                    Task { [self] in
                        let curUrl = await coordinator.getUrl()
                        if let fresh = try? await linkCoordinator.refresh(currentUrl: curUrl, skipSameHost: true),
                           !fresh.isEmpty, fresh != curUrl {
                            await coordinator.setUrl(fresh)
                            let n = await coordinator.reconnectAllActive(reason: "0 B/s 自动换链")
                            self.onLog?("[\(self.spec.fileName)] 0 B/s 自动换链成功，已触发 \(n) 条在途分片重连")
                        }
                    }
                }

                if actions.triggerStallAbort {
                    await coordinator.cancelAllInFlightForPause()
                    break
                }

                // Every 1 second (every 2 ticks): honest-flush periodic `.geziresume` snapshot
                if tickIndex % 2 == 0 {
                    await self.saveHonestResumeSnapshot(
                        coordinator: coordinator,
                        writer: writer,
                        headers: effectiveHeaders,
                        finalSave: false
                    )
                }
            }
        }

        // 7) Worker Pool + VerifyGuardRounds = 3
        for guardRound in 0...Self.verifyGuardRounds {
            if isPaused || isCancelled || Task.isCancelled { break }
            let fatalNow = await coordinator.getFatalError() != nil
            let stalledNow = await coordinator.isStallAborted()
            if fatalNow || stalledNow { break }

            if guardRound > 0 {
                onLog?("[\(spec.fileName)] 收尾守卫：仍有分片未下满，继续补齐（第 \(guardRound)/\(Self.verifyGuardRounds) 轮）")
            }

            await withTaskGroup(of: Void.self) { group in
                for workerId in 0..<targetConns {
                    group.addTask { [self] in
                        await self.workerLoop(
                            workerId: workerId,
                            taskId: taskId,
                            protocolMode: effectiveProtocolMode,
                            headers: effectiveHeaders,
                            coordinator: coordinator,
                            writer: writer,
                            bandwidth: bandwidth,
                            linkCoordinator: linkCoordinator,
                            rangeDowngradeGate: rangeDowngradeGate
                        )
                    }
                }
                await group.waitForAll()
            }

            if await coordinator.isAllDone() { break }
        }

        tickerTask.cancel()
        moovTask?.cancel()

        // 8) Terminal state handling
        if isCancelled {
            try? await writer.closeWriter(syncToDisk: false)
            cleanupCancelledFiles()
            return .cancelled
        }

        if isPaused {
            await saveHonestResumeSnapshot(coordinator: coordinator, writer: writer, headers: effectiveHeaders, finalSave: true)
            let snap = await coordinator.captureResumeState(headers: effectiveHeaders, finalSave: true)?.state
            try? await writer.closeWriter(syncToDisk: true)
            return .paused(downloadedBytes: snap?.downloadedBytes ?? 0, totalBytes: totalBytes)
        }

        if await coordinator.isStallAborted() {
            await saveHonestResumeSnapshot(coordinator: coordinator, writer: writer, headers: effectiveHeaders, finalSave: true)
            try? await writer.closeWriter(syncToDisk: true)
            return .failed(reason: "下载停滞或收尾持续极低速，进度已保留可重试续传", stalled: true)
        }

        if let fatal = await coordinator.getFatalError() {
            await saveHonestResumeSnapshot(coordinator: coordinator, writer: writer, headers: effectiveHeaders, finalSave: true)
            try? await writer.closeWriter(syncToDisk: true)
            let stalled = await coordinator.stallCount >= max(4, targetConns / 2)
            return .failed(reason: fatal, stalled: stalled)
        }

        // Flush to disk before verification
        await coordinator.setPhase("正在写入磁盘…")
        do {
            _ = try await writer.flushAll(force: true, timeoutMs: 30_000)
            try await writer.closeWriter(syncToDisk: true)
        } catch {
            await saveHonestResumeSnapshot(coordinator: coordinator, writer: writer, headers: effectiveHeaders, finalSave: true)
            return .failed(reason: error.localizedDescription, stalled: false)
        }

        guard let finalState = await coordinator.captureResumeState(headers: effectiveHeaders, finalSave: true)?.state else {
            return .failed(reason: "下载状态异常（无法生成分片汇总）", stalled: true)
        }

        guard finalState.isComplete else {
            FileResumeStore.save(finalState, for: spec.destinationPath)
            return .failed(reason: "下载未完整结束（\(finalState.downloadedBytes)/\(totalBytes)），已保留续传进度", stalled: true)
        }

        // 9) Stable length-mismatch check (preserve file & warn instead of looping/deleting!)
        let lengthProbe = await Self.probeFileLengthStable(path: spec.destinationPath)
        switch lengthProbe {
        case .missing:
            FileResumeStore.save(finalState, for: spec.destinationPath)
            return .failed(reason: "目标文件不存在（可能被移动或磁盘离线）", stalled: false)
        case .unreadable(let errMsg):
            onLog?("[\(spec.fileName)] 无法读取目标文件长度（\(errMsg)），已保留文件，按完成处理")
            FileResumeStore.clear(for: spec.destinationPath)
            let peak = await coordinator.peakBps
            return .completed(totalBytes: totalBytes, peakBps: peak, verifyDetail: "文件已保留（长度暂不可读）")
        case .ok(let actualLen):
            if totalBytes > 0 && actualLen != totalBytes {
                let detail = "长度不符（期望 \(totalBytes) 字节，实际 \(actualLen) 字节，文件已保留）"
                onLog?("[\(spec.fileName)] 收尾长度核对：\(detail)")
                FileResumeStore.clear(for: spec.destinationPath)
                let peak = await coordinator.peakBps
                return .completed(totalBytes: actualLen, peakBps: peak, verifyDetail: detail)
            }
            if spec.expectedSize > 0 && totalBytes > 0 && totalBytes < spec.expectedSize && (spec.expectedSize - totalBytes) > 1024 * 1024 {
                let detail = "长度不符（直链 \(totalBytes) 字节 < 网盘列表 \(spec.expectedSize) 字节，疑似预览流/截断，文件已保留）"
                onLog?("[\(spec.fileName)] \(detail)")
                FileResumeStore.clear(for: spec.destinationPath)
                let peak = await coordinator.peakBps
                return .completed(totalBytes: actualLen, peakBps: peak, verifyDetail: detail)
            }
        }

        // 10) Integrity verification (Fast or Strict)
        await coordinator.setPhase("正在校验文件完整性…")
        let verifyOutcome = await IntegrityVerifier.verify(
            filePath: spec.destinationPath,
            expectedTotalBytes: totalBytes,
            chunks: finalState.chunks,
            panKind: spec.panKind,
            expectedMd5: spec.expectedMd5,
            expectedSha1: spec.expectedSha1,
            expectedSha256: spec.expectedSha256,
            strictMode: spec.strictVerify,
            sampleUrl: await coordinator.getUrl(),
            sampleHeaders: effectiveHeaders,
            useSystemProxy: spec.useSystemProxy
        )
        await coordinator.setPhase("")

        if verifyOutcome.status == .failed {
            // Preserve file and resume state on verification failure
            FileResumeStore.save(finalState, for: spec.destinationPath)
            return .failed(reason: verifyOutcome.detail, stalled: false)
        }

        FileResumeStore.clear(for: spec.destinationPath)
        let finalSnap = await coordinator.tickWatchdogAndSnapshot(
            instantBps: bandwidth.instantBps(),
            smoothedBps: bandwidth.smoothedBps(),
            isPaused: false
        ).snapshot
        onProgress?(DownloadProgressSnapshot(
            downloadedBytes: totalBytes,
            totalBytes: totalBytes,
            speedBps: finalSnap.speedBps,
            peakSpeedBps: finalSnap.peakSpeedBps,
            activeConnections: 0,
            targetConnections: targetConns,
            laneProgress: Array(repeating: 1.0, count: 32),
            displaySpeedBps: finalSnap.displaySpeedBps,
            phase: "",
            protocolLabel: finalSnap.protocolLabel
        ))
        onLog?("[\(spec.fileName)] 下载完成（\(FormatUtil.bytes(totalBytes))，峰值 \(FormatUtil.speed(Double(finalSnap.peakSpeedBps)))，\(verifyOutcome.detail)）")
        return .completed(totalBytes: totalBytes, peakBps: finalSnap.peakSpeedBps, verifyDetail: verifyOutcome.detail)
    }

    // MARK: - Honest-Flush Resume Snapshot Helper

    private func saveHonestResumeSnapshot(
        coordinator: Coordinator,
        writer: SharedFileWriter,
        headers: [String: String],
        finalSave: Bool
    ) async {
        guard ResumeSnapshotPolicy.shouldSave(paused: isPaused, finalSave: finalSave) else { return }
        guard !isCancelled else { return }

        // Capture positions BEFORE flushing so snapshot never records bytes written after flush
        guard let captured = await coordinator.captureResumeState(headers: headers, finalSave: finalSave) else {
            return
        }

        let drained = (try? await writer.flushAll(force: finalSave, timeoutMs: 15_000)) ?? false
        guard drained else { return }

        FileResumeStore.save(captured.state, for: spec.destinationPath)
        await coordinator.markResumeSaved(signature: captured.signature)
    }

    // MARK: - Worker Loop

    private func workerLoop(
        workerId: Int,
        taskId: String,
        protocolMode: PanProtocolMode,
        headers: [String: String],
        coordinator: Coordinator,
        writer: SharedFileWriter,
        bandwidth: BandwidthTracker,
        linkCoordinator: LinkRefreshCoordinator,
        rangeDowngradeGate: RangeDowngradeGate
    ) async {
        // Stagger first 8 workers slightly (0..175ms) to avoid simultaneous TLS handshake storms
        let staggerSlots = min(workerId, 7)
        if staggerSlots > 0 {
            try? await Task.sleep(nanoseconds: UInt64(staggerSlots) * 25_000_000)
        }

        var consecutiveFatalLikeErrors = 0
        var idleRounds = 0

        while !isPaused && !isCancelled && !Task.isCancelled {
            let fatalNow = await coordinator.getFatalError() != nil
            let stalledNow = await coordinator.isStallAborted()
            if fatalNow || stalledNow { return }

            // Wait on PauseGate BEFORE opening any network connection
            do {
                try await pauseGate.waitIfPaused()
            } catch {
                return
            }
            if isPaused || isCancelled || Task.isCancelled { return }

            // Throttle worker cap: excess workers yield without exiting until task completes
            if await !coordinator.isWorkerAllowed(workerId) {
                if await coordinator.isAllDone() { return }
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }

            guard let claimed = await coordinator.claimNextChunk(workerId: workerId) else {
                if await coordinator.isAllDone() { return }
                if await !coordinator.hasPendingOrInFlight() { return }
                idleRounds = min(6, idleRounds + 1)
                let delayMs = min(500, 50 << min(idleRounds, 3))
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                continue
            }

            if claimed.chunkId < 0 {
                // Only cooling-down chunks remain; sleep briefly without holding any chunk
                let waitNs = UInt64(max(0.05, claimed.cooldownWait) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: waitNs)
                continue
            }

            idleRounds = 0
            let rangeStart = claimed.nextOffset
            let rangeEnd = claimed.end
            guard rangeStart <= rangeEnd else {
                await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId)
                continue
            }

            let url = await coordinator.getUrl()

            // Launch actual streamTask and register IT directly so watchdog cancellation stops the stream immediately!
            let streamTask = Task<Error?, Never> { [self] in
                final class CursorBox: @unchecked Sendable {
                    var value: Int64
                    init(_ v: Int64) { self.value = v }
                }
                let writeCursor = CursorBox(rangeStart)
                do {
                    let result = try await AdaptiveChunkTransport.shared.streamRange(
                        url: url,
                        start: rangeStart,
                        end: rangeEnd,
                        headers: headers,
                        taskId: taskId,
                        protocolMode: protocolMode,
                        useSystemProxy: self.spec.useSystemProxy,
                        timeout: 25
                    ) { data in
                        guard !data.isEmpty else { return }
                        if self.isPaused || self.isCancelled { throw CancellationError() }

                        // Global rate limiter inside read loop
                        try await GlobalRateLimiter.shared.acquire(bytes: data.count)

                        let (accepted, finished) = await coordinator.recordProgress(
                            chunkId: claimed.chunkId,
                            workerId: workerId,
                            proposedCount: Int64(data.count)
                        )
                        if accepted > 0 {
                            let toWrite = Int(accepted) == data.count ? data : data.prefix(Int(accepted))
                            try await writer.write(offset: writeCursor.value, data: toWrite)
                            writeCursor.value += accepted
                            bandwidth.record(bytes: accepted)
                        }
                        if finished {
                            throw CancellationError()
                        }
                    }
                    await coordinator.setProtocolLabel(result.protocolLabel)
                    return nil
                } catch is CancellationError {
                    return nil
                } catch {
                    return error
                }
            }

            await coordinator.registerWorkerTask(workerId: workerId, chunkId: claimed.chunkId, task: streamTask)
            let err = await withTaskCancellationHandler {
                await streamTask.value
            } onCancel: {
                streamTask.cancel()
            }
            let wasEvicted = await coordinator.wasThrottleEvicted(workerId: workerId)
            let reconnectReason = await coordinator.reconnectReason(workerId: workerId)

            if isPaused || isCancelled || Task.isCancelled {
                await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId)
                return
            }

            if wasEvicted || reconnectReason != nil {
                // Clean handoff back to queue (tiny 50ms yield on slow reconnect to avoid hot loop)
                await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: reconnectReason != nil ? 0.05 : 0)
                continue
            }

            if let err {
                if let rt = err as? RangeTransportError {
                    switch rt {
                    case .linkExpired:
                        await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId)
                        do {
                            if let fresh = try await linkCoordinator.refresh(currentUrl: url), !fresh.isEmpty {
                                await coordinator.setUrl(fresh)
                                onLog?("[\(spec.fileName)] 直链失效，已自动刷新直链继续下载")
                                consecutiveFatalLikeErrors = 0
                                continue
                            } else {
                                await coordinator.setFatalError(rt.localizedDescription)
                                return
                            }
                        } catch {
                            await coordinator.setFatalError("直链失效且自动刷新失败：\(error.localizedDescription)")
                            return
                        }

                    case .httpError(let status, _) where status == 502 || status == 503 || status == 504:
                        if await coordinator.tryConsumeTransientRefresh(chunkId: claimed.chunkId) {
                            if let fresh = try? await linkCoordinator.refresh(currentUrl: url), !fresh.isEmpty {
                                await coordinator.setUrl(fresh)
                            }
                            try? await Task.sleep(nanoseconds: Self.transientRefreshDelayNs)
                            await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: 0.5, incrementFailover: true)
                            continue
                        }
                        let delay = await coordinator.nextBackoffSeconds(chunkId: claimed.chunkId)
                        await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: delay, incrementFailover: true)
                        continue

                    case .rateLimited:
                        if await coordinator.tryConsumeTransientRefresh(chunkId: claimed.chunkId) {
                            if let fresh = try? await linkCoordinator.refresh(currentUrl: url), !fresh.isEmpty {
                                await coordinator.setUrl(fresh)
                            }
                            try? await Task.sleep(nanoseconds: Self.transientRefreshDelayNs)
                        }
                        let delay = max(1.0, await coordinator.nextBackoffSeconds(chunkId: claimed.chunkId))
                        await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: delay, incrementFailover: true)
                        continue

                    case .rangeIgnored:
                        let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
                        if rangeDowngradeGate.observe(nowMs: nowMs) {
                            await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId)
                            await coordinator.setFatalError(rt.localizedDescription)
                            return
                        }
                        let delay = await coordinator.nextBackoffSeconds(chunkId: claimed.chunkId)
                        await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: delay, incrementFailover: true)
                        continue

                    case .readTimeout, .timeout, .earlyEOF, .connectionClosed, .startMismatch:
                        // Non-cancel read timeout & transport disconnect: info-level log + cooldown requeue (NEVER kill worker!)
                        if await coordinator.shouldLogDisconnectNow() {
                            onLog?("[信息] 分片 \(claimed.chunkId) 连接中断，准备重试（\(rt.localizedDescription)）")
                        }
                        let delay = await coordinator.nextBackoffSeconds(chunkId: claimed.chunkId)
                        await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: delay, incrementFailover: true)
                        continue

                    case .invalidUrl, .httpError:
                        consecutiveFatalLikeErrors += 1
                        let delay = await coordinator.nextBackoffSeconds(chunkId: claimed.chunkId)
                        await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: delay, incrementFailover: true)
                        if consecutiveFatalLikeErrors > 25 {
                            await coordinator.setFatalError("连接连续失败过多：\(rt.localizedDescription)")
                            return
                        }
                        continue
                    }
                } else if err.localizedDescription.contains("写盘失败") || !RetryPolicy.isRetryableFailure(err.localizedDescription) {
                    await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId)
                    await coordinator.setFatalError(err.localizedDescription)
                    return
                } else {
                    if await coordinator.shouldLogDisconnectNow() {
                        onLog?("[信息] 分片 \(claimed.chunkId) 连接中断，准备重试（\(err.localizedDescription)）")
                    }
                    let delay = await coordinator.nextBackoffSeconds(chunkId: claimed.chunkId)
                    await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId, cooldownSec: delay, incrementFailover: true)
                    continue
                }
            } else {
                consecutiveFatalLikeErrors = 0
                await coordinator.releaseChunk(chunkId: claimed.chunkId, workerId: workerId)
            }
        }
    }

    // MARK: - MP4 Moov Prefetch & Playback Range Rescue

    private func prefetchMp4Moov(url: String, totalBytes: Int64, headers: [String: String], writer: SharedFileWriter) async {
        for budgetSec in [30.0, 60.0] {
            if isCancelled || isPaused || Task.isCancelled { return }
            do {
                let headEnd = min(totalBytes - 1, Int64(Mp4Moov.headProbeBytes) - 1)
                let head = try await HttpRangeTransport.fetchRangeData(
                    url: url,
                    start: 0,
                    end: headEnd,
                    headers: headers,
                    useSystemProxy: spec.useSystemProxy,
                    timeout: budgetSec
                )
                guard let mdatEnd = Mp4Moov.findMdatEnd(head: head, totalSize: totalBytes) else {
                    return
                }
                let tailEnd = min(totalBytes - 1, mdatEnd + Int64(Mp4Moov.tailProbeBytes) - 1)
                let tail = try await HttpRangeTransport.fetchRangeData(
                    url: url,
                    start: mdatEnd,
                    end: tailEnd,
                    headers: headers,
                    useSystemProxy: spec.useSystemProxy,
                    timeout: budgetSec
                )
                if let moov = Mp4Moov.findMoovInTail(tail: tail, tailStartOffset: mdatEnd, totalSize: totalBytes) {
                    let moovEnd = moov.offset + moov.size - 1
                    if moovEnd <= tailEnd {
                        let relStart = Int(moov.offset - mdatEnd)
                        let slice = tail.subdata(in: relStart..<(relStart + Int(moov.size)))
                        _ = await writer.writeBypass(offset: moov.offset, data: slice)
                    } else if moov.size <= 32 * 1024 * 1024 {
                        let fullMoov = try await HttpRangeTransport.fetchRangeData(
                            url: url,
                            start: moov.offset,
                            end: moovEnd,
                            headers: headers,
                            useSystemProxy: spec.useSystemProxy,
                            timeout: budgetSec
                        )
                        _ = await writer.writeBypass(offset: moov.offset, data: fullMoov)
                    }
                    _ = try? await writer.flushAll(force: true, timeoutMs: 5000)
                    onLog?("[\(spec.fileName)] 已预取 MP4 尾部 moov 索引（\(FormatUtil.bytes(moov.size))），支持边下边播")
                    return
                }
                return
            } catch {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func performRescueRange(from: Int64, to: Int64, coordinator: Coordinator, writer: SharedFileWriter) async {
        let total = await coordinator.totalBytes
        let s = max(Int64(0), from)
        let e = total > 0 ? min(total - 1, to) : to
        let len = e - s + 1
        guard len > 0, len <= PlaybackRange.rescueMaxBytes else { return }
        guard !writer.ledger.covers(from: s, to: e) else { return }
        guard await coordinator.tryAcquireRescue(offset: s) else { return }
        defer { Task { await coordinator.releaseRescue() } }

        let url = await coordinator.getUrl()
        let headers = controlLock.withLock { currentHeaders }
        let pieceTarget: Int64 = (spec.panKind == .quark || spec.panKind == .uc) ? (256 * 1024) : (512 * 1024)
        let pieces = max(1, min(16, Int(len / pieceTarget)))
        let pieceBytes = (len + Int64(pieces) - 1) / Int64(pieces)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<pieces {
                let pStart = s + Int64(i) * pieceBytes
                if pStart > e { continue }
                let pEnd = min(pStart + pieceBytes - 1, e)
                group.addTask { [self] in
                    guard let data = try? await HttpRangeTransport.fetchRangeData(
                        url: url,
                        start: pStart,
                        end: pEnd,
                        headers: headers,
                        useSystemProxy: self.spec.useSystemProxy,
                        timeout: 15
                    ), Int64(data.count) == (pEnd - pStart + 1) else { return }
                    if await writer.writeBypass(offset: pStart, data: data) {
                        await coordinator.syncChunkPositions(from: writer.ledger)
                    }
                }
            }
            await group.waitForAll()
        }
        _ = try? await writer.flushAll(force: true, timeoutMs: 5000)
        await coordinator.syncChunkPositions(from: writer.ledger)
    }

    // MARK: - Sequential Non-Range Fallback

    private func runSequentialFallback(url: String, expectedSize: Int64, isHdd: Bool, headers: [String: String]) async -> DownloadOutcome {
        if expectedSize > 0 {
            let check = DiskSpaceChecker.checkSpace(forPath: spec.destinationPath, requiredBytes: expectedSize)
            if !check.ok {
                let availStr = check.available.map { FormatUtil.bytes($0) } ?? "未知"
                return .failed(reason: "磁盘空间不足：需要 \(FormatUtil.bytes(expectedSize))，可用 \(availStr)", stalled: false)
            }
        }

        let writer: SharedFileWriter
        do {
            writer = try SharedFileWriter(
                path: spec.destinationPath,
                totalBytes: max(0, expectedSize),
                isResume: false,
                isHdd: isHdd,
                maxBufferBytes: spec.memoryBufferBytes
            )
        } catch {
            return .failed(reason: error.localizedDescription, stalled: false)
        }

        final class SequentialCursor: @unchecked Sendable {
            var value: Int64 = 0
        }
        let cursor = SequentialCursor()
        let bandwidth = BandwidthTracker()
        let startedAt = Date()
        do {
            let written = try await HttpRangeTransport.streamFull(
                url: url,
                headers: headers,
                useSystemProxy: spec.useSystemProxy
            ) { data in
                try await GlobalRateLimiter.shared.acquire(bytes: data.count)
                let off = cursor.value
                cursor.value += Int64(data.count)
                try await writer.write(offset: off, data: data)
                bandwidth.record(bytes: Int64(data.count))
                let cur = cursor.value
                let inst = bandwidth.instantBps()
                let smooth = bandwidth.smoothedBps()
                self.onProgress?(DownloadProgressSnapshot(
                    downloadedBytes: cur,
                    totalBytes: max(expectedSize, cur),
                    speedBps: inst,
                    peakSpeedBps: Int64(max(inst, smooth)),
                    activeConnections: 1,
                    targetConnections: 1,
                    laneProgress: expectedSize > 0 ? [min(1.0, Double(cur) / Double(expectedSize))] : [],
                    displaySpeedBps: smooth > 0 ? smooth : inst,
                    phase: "",
                    protocolLabel: "HTTP/1.1"
                ))
            }
            try await writer.closeWriter(syncToDisk: true)
            FileResumeStore.clear(for: spec.destinationPath)
            let dt = max(0.1, Date().timeIntervalSince(startedAt))
            return .completed(totalBytes: written, peakBps: Int64(Double(written) / dt), verifyDetail: "单流下载完成")
        } catch is CancellationError {
            try? await writer.closeWriter(syncToDisk: false)
            if isCancelled {
                cleanupCancelledFiles()
                return .cancelled
            }
            return .paused(downloadedBytes: cursor.value, totalBytes: expectedSize)
        } catch {
            try? await writer.closeWriter(syncToDisk: false)
            return .failed(reason: error.localizedDescription, stalled: false)
        }
    }

    private func cleanupCancelledFiles() {
        FileResumeStore.clear(for: spec.destinationPath)
        try? FileManager.default.removeItem(atPath: spec.destinationPath)
    }

    private func currentPausedOutcome() -> DownloadOutcome {
        if let st = FileResumeStore.load(for: spec.destinationPath) {
            return .paused(downloadedBytes: st.downloadedBytes, totalBytes: st.totalBytes)
        }
        return .paused(downloadedBytes: 0, totalBytes: spec.expectedSize)
    }

    /// Partitions `[0, totalBytes - 1]` into contiguous initial chunks using `ChunkSplitter`.
    public static func buildInitialChunks(totalBytes: Int64, workers: Int) -> [ResumeChunk] {
        let slices = ChunkSplitter.split(totalBytes: totalBytes, threads: workers)
        return slices.map { ResumeChunk(start: $0.start, end: $0.end, position: 0) }
    }
}
