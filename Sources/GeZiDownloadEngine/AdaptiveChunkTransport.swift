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

/// Native Swift port of upstream v2.5.1 `H2ChunkTransport.cs`:
///
/// - Per-host protocol discovery (`unknown` -> `h2` / `h1`) with zero extra probe requests:
///   learns from `PreflightInfo.negotiatedProtocol` or the first chunk's `URLSessionTaskMetrics`.
/// - **H2 path**: pool of independent `URLSession` instances (`httpMaximumConnectionsPerHost = 1`),
///   adaptive TCP scaling (capacity + per-conn bandwidth trial), soft-retire on errors or
///   zero-throughput while task throughput is healthy, draining trim on target drop.
/// - **H1 path**: direct H1 uses `HttpRangeTransport.streamRangeDirectH1` (`NWConnection`, ALPN `"http/1.1"`);
///   proxied H1 uses pooled `URLSession` (`1` stream/conn); governed by `h1DesiredConnections`
///   adaptive controller (growth trial, failure-window backoff, idle TCP shrink, immediate retire on read timeout).
public final class AdaptiveChunkTransport: @unchecked Sendable {
    public static let shared = AdaptiveChunkTransport()

    public enum HostProtocol: Int, Sendable {
        case unknown = 0
        case h2 = 1
        case h1 = 2
    }

    private static let configLock = NSLock()
    private static var _maxConnections: Int = 64
    private static var _log: (@Sendable (String) -> Void)?

    /// Maximum H2 TCP connections per task (default 64, clamped to `2...128`).
    public static var maxConnections: Int {
        get { configLock.withLock { _maxConnections } }
        set { configLock.withLock { _maxConnections = max(2, min(128, newValue)) } }
    }

    /// Optional diagnostic log sink (receives `[h1]` / `[h2]` protocol discovery & 20s pool summaries).
    public static var log: (@Sendable (String) -> Void)? {
        get { configLock.withLock { _log } }
        set { configLock.withLock { _log = newValue } }
    }

    private static func writeLog(_ msg: String) {
        if let sink = log {
            sink(msg)
        }
    }

    // MARK: - Internal State Types

    private final class HostProtocolState {
        let sync = NSLock()
        var proto: HostProtocol = .unknown
        var probeFailures: Int = 0
        var cooldownUntilTicks: Int64 = 0
        var lastProbeTicks: Int64 = 0
        var lastLoggedProtocol: HostProtocol? = nil
        let key: String

        init(key: String) {
            self.key = key
        }

        var currentProtocol: HostProtocol {
            sync.withLock { proto }
        }
    }

    private final class Conn {
        let session: URLSession
        let delegate: URLSessionStreamDelegate
        let host: String
        let taskId: String
        unowned let pool: PoolState
        let sync = NSLock()

        var inFlight: Int = 0
        var h1Active: Bool = false
        var failures: Int = 0
        var retired: Bool = false
        var draining: Bool = false
        var bytesIn: Int64 = 0
        var lowSec: Int = 0
        var disposed: Bool = false

        init(session: URLSession, delegate: URLSessionStreamDelegate, host: String, taskId: String, pool: PoolState) {
            self.session = session
            self.delegate = delegate
            self.host = host
            self.taskId = taskId
            self.pool = pool
        }

        func dispose() {
            let shouldInvalidate: Bool = sync.withLock {
                if disposed { return false }
                disposed = true
                return true
            }
            if shouldInvalidate {
                session.finishTasksAndInvalidate()
            }
        }
    }

    private final class PoolState {
        let key: String
        let host: String
        let taskId: String
        let useProxy: Bool
        let protocolState: HostProtocolState
        var conns: [Conn] = []
        var waiters: [(id: UUID, cont: CheckedContinuation<Void, Never>)] = []

        init(key: String, host: String, taskId: String, useProxy: Bool, protocolState: HostProtocolState) {
            self.key = key
            self.host = host
            self.taskId = taskId
            self.useProxy = useProxy
            self.protocolState = protocolState
        }
    }

    private final class TaskState {
        let sync = NSLock()
        var targetStreams: Int = 1
        var poolCount: Int = 1
        var maxConnectionsForTask: Int = 64
        var desiredConnections: Int = 1

        // H2 adaptive state
        var trialActive: Bool = false
        var trialForBandwidth: Bool = false
        var streamTrialActive: Bool = false
        var trialFromConnections: Int = 1
        var trialBytes: Int64 = 0
        var trialStartBps: Double = 0
        var trialStartTicks: Int64 = 0
        var trialSamples: Int = 0
        var growthCooldownUntilTicks: Int64 = 0
        var growthFailureStreak: Int = 0
        var baselineBps: Double = 0
        var baselineVariance: Double = 0
        var baselineSamples: Int64 = 0
        var peakBps: Double = 0
        var lastTuneTicks: Int64 = 0
        var wireBytes: Int64 = 0
        var limitPerConn: Int = 1
        var perConnInitialized: Bool = false
        var perConnCeiling: Int = 0
        var tcpScaleCeiling: Int = 0
        var tcpScaleFailures: Int = 0
        var tcpScaleCooldownUntilTicks: Int64 = 0
        var lastStepDownTicks: Int64 = 0
        var successSinceRetire: Int = 0
        var suppressRetire: Int = 0
        var throttleActive: Bool = false
        var preThrottleStreams: Int = 1
        var preThrottleDesiredConnections: Int = 1
        var preThrottleLimitPerConn: Int = 1
        var lastPoolReportTicks: Int64 = 0
        var lastAcquireTickTicks: Int64 = 0
        var lastBps: Double = 0

        // Protocol pool counts & H1 adaptive state
        var unknownPoolCount: Int = 0
        var h1PoolCount: Int = 0
        var h2PoolCount: Int = 0
        var h1DesiredConnections: Int = 0
        var h1InitializedPoolCount: Int = 0
        var h1Initialized: Bool = false
        var h1TrialActive: Bool = false
        var h1TrialFromConnections: Int = 0
        var h1TrialBytes: Int64 = 0
        var h1TrialStartBps: Double = 0
        var h1TrialStartTicks: Int64 = 0
        var h1TrialSamples: Int = 0
        var h1TrialFailures: Int = 0
        var h1GrowthCooldownUntilTicks: Int64 = 0
        var h1GrowthFailureStreak: Int = 0
        var h1BaselineBps: Double = 0
        var h1BaselineVariance: Double = 0
        var h1BaselineSamples: Int64 = 0
        var h1LastTuneTicks: Int64 = 0
        var h1WireBytes: Int64 = 0
        var h1ActiveStreams: Int = 0
        var h1FailureCount: Int = 0
        var h1FailureWindowStartTicks: Int64 = 0
        var h1IdleSinceTicks: Int64 = 0
        var h1ShrinkCooldownUntilTicks: Int64 = 0
        var preThrottleH1DesiredConnections: Int = 0
        var preThrottleH1TargetStreams: Int = 0
    }

    private let gate = NSLock()
    private var pools: [String: PoolState] = [:]
    private var taskStates: [String: TaskState] = [:]
    private var hostProtocols: [String: HostProtocolState] = [:]
    private var lastReviveTicks: Int64 = 0

    public init() {}

    // MARK: - Public Lifecycle & Control API

    /// Seeds host protocol from `PreflightInfo.negotiatedProtocol` (`"HTTP/2"` or `"HTTP/1.1"`)
    /// so the very first worker chunk already takes the right path with zero extra probe requests.
    public func seedProtocol(
        url urlString: String,
        useSystemProxy: Bool,
        protocolMode: PanProtocolMode,
        negotiatedProtocol: String
    ) {
        let uri = URL(string: urlString)
        let host = uri?.host ?? urlString
        let authority = authorityOf(uri: uri, fallback: host)
        let effectiveProxy = effectiveUseProxy(uri: uri, useSystemProxy: useSystemProxy)
        let pKey = protocolKeyFor(uri: uri, fallbackHost: host, useProxy: effectiveProxy, preference: protocolMode)
        let state = protocolStateFor(key: pKey)

        if protocolMode == .h1 {
            markHostProtocol(state, protocol: .h1, hostLabel: authority)
            return
        }
        let lower = negotiatedProtocol.lowercased()
        if lower.contains("2") || lower.contains("3") {
            markHostProtocol(state, protocol: .h2, hostLabel: authority)
        } else if lower.contains("1.1") || lower.contains("http/1") {
            markHostProtocol(state, protocol: .h1, hostLabel: authority)
        }
    }

    public func protocolLabel(for urlString: String, useSystemProxy: Bool, protocolMode: PanProtocolMode) -> String {
        let uri = URL(string: urlString)
        let host = uri?.host ?? urlString
        let effectiveProxy = effectiveUseProxy(uri: uri, useSystemProxy: useSystemProxy)
        let pKey = protocolKeyFor(uri: uri, fallbackHost: host, useProxy: effectiveProxy, preference: protocolMode)
        switch protocolStateFor(key: pKey).currentProtocol {
        case .h2: return "HTTP/2"
        case .h1: return "HTTP/1.1"
        case .unknown: return ""
        }
    }

    public func setTargetStreams(_ streams: Int, taskId: String = "") {
        let clamped = AdaptiveTuning.clamp(streams, min: 1, max: ChunkSplitter.maxRealConcurrency)
        let st = stateOf(taskId)
        st.sync.withLock {
            let decreased = clamped < st.targetStreams
            if st.targetStreams != clamped {
                st.targetStreams = clamped
                st.trialActive = false
                st.trialForBandwidth = false
                st.trialBytes = 0
                st.trialSamples = 0
                if st.h1TrialActive {
                    st.h1DesiredConnections = st.h1TrialFromConnections
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                }
                st.h1TrialFailures = 0
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = 0
                st.h1IdleSinceTicks = 0
                st.h1ShrinkCooldownUntilTicks = 0
            }

            let maxConn = maxConnectionsForTaskLocked(st)
            st.maxConnectionsForTask = maxConn
            let h2Streams = h2TargetStreamsLocked(st)
            if !st.perConnInitialized && h2Streams > 1 {
                st.limitPerConn = AdaptiveTuning.initialPerConnLimit(streams: h2Streams, maxConnections: maxConn)
                st.perConnInitialized = true
                let initTcp = min(h2Streams, AdaptiveTuning.initialTcpCount(maxConnections: maxConn, streams: h2Streams))
                if st.desiredConnections < initTcp { st.desiredConnections = initTcp }
            }

            if st.throttleActive {
                if decreased {
                    st.desiredConnections = AdaptiveTuning.scaledTcpTarget(
                        preTcp: st.preThrottleDesiredConnections,
                        preStreams: st.preThrottleStreams,
                        newStreams: clamped,
                        maxConnections: maxConn
                    )
                }
            } else {
                let needTcp = AdaptiveTuning.tcpTargetForStreams(
                    streams: h2Streams,
                    perConnLimit: max(1, st.limitPerConn),
                    maxConnections: maxConn
                )
                if decreased {
                    if st.desiredConnections > needTcp { st.desiredConnections = needTcp }
                } else {
                    if st.desiredConnections < needTcp { st.desiredConnections = needTcp }
                }
                st.desiredConnections = AdaptiveTuning.clamp(st.desiredConnections, min: 1, max: maxConn)
            }

            if st.h1PoolCount > 0 {
                ensureH1InitializedLocked(st)
                let h1Target = h1TargetStreamsLocked(st)
                if st.throttleActive {
                    let preTarget = st.preThrottleH1TargetStreams > 0 ? st.preThrottleH1TargetStreams : h1Target
                    let preDesired = st.preThrottleH1DesiredConnections > 0 ? st.preThrottleH1DesiredConnections : h1DesiredConnectionsLocked(st)
                    st.h1DesiredConnections = AdaptiveTuning.scaledTcpTarget(
                        preTcp: preDesired,
                        preStreams: preTarget,
                        newStreams: h1Target,
                        maxConnections: h1Target
                    )
                } else if decreased {
                    if st.h1DesiredConnections > h1Target { st.h1DesiredConnections = h1Target }
                } else {
                    let initial = h1InitialDesiredLocked(st)
                    if st.h1DesiredConnections < initial { st.h1DesiredConnections = initial }
                }
                st.h1DesiredConnections = AdaptiveTuning.clamp(st.h1DesiredConnections, min: st.h1PoolCount, max: max(st.h1PoolCount, h1Target))
            }
        }
        enforceTarget(taskId: taskId)
    }

    public func setPoolCount(_ poolsCount: Int, taskId: String = "") {
        let count = AdaptiveTuning.clamp(poolsCount, min: 1, max: ChunkSplitter.maxRealConcurrency)
        let st = stateOf(taskId)
        st.sync.withLock {
            st.poolCount = count
            if st.h1PoolCount > 0 {
                ensureH1InitializedLocked(st)
                let h1Target = h1TargetStreamsLocked(st)
                st.h1IdleSinceTicks = 0
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = 0
                st.h1TrialFailures = 0
                st.h1ShrinkCooldownUntilTicks = 0
                if st.h1TrialActive {
                    st.h1DesiredConnections = st.h1TrialFromConnections
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                }
                if st.throttleActive {
                    let preTarget = st.preThrottleH1TargetStreams > 0 ? st.preThrottleH1TargetStreams : h1Target
                    let preDesired = st.preThrottleH1DesiredConnections > 0 ? st.preThrottleH1DesiredConnections : h1DesiredConnectionsLocked(st)
                    st.h1DesiredConnections = AdaptiveTuning.scaledTcpTarget(
                        preTcp: preDesired,
                        preStreams: preTarget,
                        newStreams: h1Target,
                        maxConnections: h1Target
                    )
                } else {
                    let initial = h1InitialDesiredLocked(st)
                    if st.h1DesiredConnections < initial { st.h1DesiredConnections = initial }
                }
                st.h1DesiredConnections = AdaptiveTuning.clamp(st.h1DesiredConnections, min: st.h1PoolCount, max: max(st.h1PoolCount, h1Target))
            }
        }
        enforceTarget(taskId: taskId)
    }

    public func beginThrottle(streamCap: Int, taskId: String = "") {
        let st = stateOf(taskId)
        st.sync.withLock {
            if !st.throttleActive {
                st.throttleActive = true
                st.suppressRetire += 1
                st.preThrottleStreams = st.targetStreams
                st.preThrottleDesiredConnections = desiredConnectionsLocked(st)
                st.preThrottleLimitPerConn = st.limitPerConn
                if st.h1TrialActive {
                    st.h1DesiredConnections = st.h1TrialFromConnections
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                    st.h1TrialFailures = 0
                }
                st.preThrottleH1DesiredConnections = h1DesiredConnectionsLocked(st)
                st.preThrottleH1TargetStreams = h1TargetStreamsLocked(st)
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = 0
                st.h1IdleSinceTicks = 0
                st.h1ShrinkCooldownUntilTicks = 0
                st.h1WireBytes = 0
                st.h1LastTuneTicks = 0
            }
            if st.trialActive {
                st.desiredConnections = st.trialFromConnections
                st.trialActive = false
                st.trialForBandwidth = false
                st.trialBytes = 0
                st.trialSamples = 0
            }
            let cap = AdaptiveTuning.clamp(streamCap, min: 1, max: ChunkSplitter.maxRealConcurrency)
            st.targetStreams = cap
            let maxConn = maxConnectionsForTaskLocked(st)
            st.desiredConnections = AdaptiveTuning.scaledTcpTarget(
                preTcp: st.preThrottleDesiredConnections,
                preStreams: st.preThrottleStreams,
                newStreams: cap,
                maxConnections: maxConn
            )
            if st.h1PoolCount > 0 {
                let h1Target = h1TargetStreamsLocked(st)
                let preTarget = st.preThrottleH1TargetStreams > 0 ? st.preThrottleH1TargetStreams : h1Target
                let preDesired = st.preThrottleH1DesiredConnections > 0 ? st.preThrottleH1DesiredConnections : h1DesiredConnectionsLocked(st)
                st.h1DesiredConnections = AdaptiveTuning.clamp(
                    AdaptiveTuning.scaledTcpTarget(preTcp: preDesired, preStreams: preTarget, newStreams: h1Target, maxConnections: max(1, h1Target)),
                    min: st.h1PoolCount,
                    max: max(st.h1PoolCount, h1Target)
                )
            }
        }
        enforceTarget(taskId: taskId)
    }

    public func updateThrottleTarget(streamCap: Int, taskId: String = "") {
        let st = stateOf(taskId)
        st.sync.withLock {
            guard st.throttleActive else { return }
            let cap = AdaptiveTuning.clamp(streamCap, min: 1, max: ChunkSplitter.maxRealConcurrency)
            st.targetStreams = cap
            let maxConn = maxConnectionsForTaskLocked(st)
            st.desiredConnections = AdaptiveTuning.scaledTcpTarget(
                preTcp: st.preThrottleDesiredConnections,
                preStreams: st.preThrottleStreams,
                newStreams: cap,
                maxConnections: maxConn
            )
            st.trialActive = false
            st.trialForBandwidth = false
            st.trialBytes = 0
            st.trialSamples = 0
            if st.h1PoolCount > 0 {
                let h1Target = h1TargetStreamsLocked(st)
                let preTarget = st.preThrottleH1TargetStreams > 0 ? st.preThrottleH1TargetStreams : h1Target
                let preDesired = st.preThrottleH1DesiredConnections > 0 ? st.preThrottleH1DesiredConnections : h1DesiredConnectionsLocked(st)
                st.h1DesiredConnections = AdaptiveTuning.clamp(
                    AdaptiveTuning.scaledTcpTarget(preTcp: preDesired, preStreams: preTarget, newStreams: h1Target, maxConnections: max(1, h1Target)),
                    min: st.h1PoolCount,
                    max: max(st.h1PoolCount, h1Target)
                )
                st.h1TrialActive = false
                st.h1TrialBytes = 0
                st.h1TrialSamples = 0
                st.h1TrialFailures = 0
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = 0
                st.h1IdleSinceTicks = 0
                st.h1ShrinkCooldownUntilTicks = 0
            }
        }
        enforceTarget(taskId: taskId)
    }

    public func endThrottle(restoreStreamCap: Int, taskId: String = "") {
        let st = stateOf(taskId)
        st.sync.withLock {
            guard st.throttleActive else { return }
            st.throttleActive = false
            if st.suppressRetire > 0 { st.suppressRetire -= 1 }
            let rawCap = restoreStreamCap > 0 ? restoreStreamCap : st.preThrottleStreams
            let cap = AdaptiveTuning.clamp(rawCap, min: 1, max: ChunkSplitter.maxRealConcurrency)
            st.targetStreams = cap
            let maxConn = maxConnectionsForTaskLocked(st)
            let restoreTcp = st.preThrottleDesiredConnections > 0 ? st.preThrottleDesiredConnections : 1
            st.desiredConnections = AdaptiveTuning.clamp(restoreTcp, min: 1, max: maxConn)
            var restoreLimit = st.preThrottleLimitPerConn > 0 ? st.preThrottleLimitPerConn : 1
            if st.perConnCeiling > 0 && restoreLimit > st.perConnCeiling {
                restoreLimit = st.perConnCeiling
            }
            st.limitPerConn = AdaptiveTuning.clamp(restoreLimit, min: 1, max: cap)
            st.trialActive = false
            st.trialForBandwidth = false
            st.trialBytes = 0
            st.trialSamples = 0
            st.lastTuneTicks = 0
            st.lastStepDownTicks = 0
            st.successSinceRetire = 0
            if st.h1PoolCount > 0 {
                let h1Target = h1TargetStreamsLocked(st)
                let restoreH1 = st.preThrottleH1DesiredConnections > 0 ? st.preThrottleH1DesiredConnections : h1InitialDesiredLocked(st)
                st.h1DesiredConnections = AdaptiveTuning.clamp(restoreH1, min: st.h1PoolCount, max: max(st.h1PoolCount, h1Target))
                st.h1TrialActive = false
                st.h1TrialBytes = 0
                st.h1TrialSamples = 0
                st.h1TrialFailures = 0
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = 0
                st.h1IdleSinceTicks = 0
                st.h1ShrinkCooldownUntilTicks = 0
                st.h1GrowthCooldownUntilTicks = 0
                st.h1GrowthFailureStreak = 0
                st.h1LastTuneTicks = 0
                st.h1WireBytes = 0
            }
        }
        enforceTarget(taskId: taskId)
    }

    public func forgetTask(_ taskId: String) {
        guard !taskId.isEmpty else { return }
        var dead: [Conn] = []
        var pendingWaiters: [CheckedContinuation<Void, Never>] = []

        gate.withLock {
            let matchingKeys = pools.keys.filter { pools[$0]?.taskId == taskId }
            for k in matchingKeys {
                if let pool = pools.removeValue(forKey: k) {
                    dead.append(contentsOf: pool.conns)
                    pendingWaiters.append(contentsOf: pool.waiters.map(\.cont))
                    pool.waiters.removeAll()
                }
            }
            taskStates.removeValue(forKey: taskId)
        }

        for w in pendingWaiters { w.resume() }
        for c in dead { c.dispose() }
    }

    public func desiredConnections(taskId: String = "") -> Int {
        let st = stateOf(taskId)
        return st.sync.withLock { desiredConnectionsLocked(st) }
    }

    public func h1DesiredConnections(taskId: String = "") -> Int {
        let st = stateOf(taskId)
        return st.sync.withLock { h1DesiredConnectionsLocked(st) }
    }

    public func activeConnections(taskId: String = "") -> Int {
        gate.withLock {
            var count = 0
            for pool in pools.values where pool.taskId == taskId {
                for c in pool.conns where !c.retired && !c.draining {
                    count += 1
                }
            }
            return count
        }
    }

    // MARK: - Main Streaming Entrypoint

    /// Streams exact inclusive byte range `[start, end]` using the host's negotiated HTTP/2 or HTTP/1.1 path.
    /// Returns `(protocolLabel, validator)`.
    public func streamRange(
        url urlString: String,
        start: Int64,
        end: Int64,
        headers: [String: String],
        taskId: String = "",
        poolKey: String? = nil,
        protocolMode: PanProtocolMode = .auto,
        useSystemProxy: Bool = false,
        timeout: TimeInterval = 30,
        onData: @Sendable (Data) async throws -> Void
    ) async throws -> (protocolLabel: String, validator: String) {
        let uri = URL(string: urlString)
        let host = uri?.host ?? ""
        let authority = authorityOf(uri: uri, fallback: host)
        let effectivePoolHost = (poolKey?.isEmpty == false) ? poolKey! : host
        let effectiveProxy = effectiveUseProxy(uri: uri, useSystemProxy: useSystemProxy)
        let pKey = protocolKeyFor(uri: uri, fallbackHost: host, useProxy: effectiveProxy, preference: protocolMode)
        let protoState = protocolStateFor(key: pKey)

        if protocolMode == .h1 && protoState.currentProtocol != .h1 {
            markHostProtocol(protoState, protocol: .h1, hostLabel: authority)
        }

        var firstError: Error?

        for attempt in 0..<2 {
            try Task.checkCancellation()
            let forceH1 = (attempt == 1)
            let conn = try await acquireConn(
                host: effectivePoolHost,
                taskId: taskId,
                protocolKey: pKey,
                useProxy: effectiveProxy
            )

            let currentProto = protoState.currentProtocol
            let useH1Path = forceH1 || currentProto == .h1
            if useH1Path {
                markH1Active(conn)
            } else if conn.sync.withLock({ conn.h1Active }) {
                markH1Inactive(conn)
            }

            do {
                var validator = ""
                if useH1Path && !effectiveProxy {
                    // Direct H1 route: raw NWConnection with ALPN "http/1.1"
                    try await HttpRangeTransport.streamRangeDirectH1(
                        url: urlString,
                        start: start,
                        end: end,
                        headers: headers,
                        timeout: timeout
                    ) { [weak self] chunk in
                        if !chunk.isEmpty {
                            self?.noteRead(conn: conn, bytes: chunk.count)
                        }
                        try await onData(chunk)
                    }
                    if forceH1 && protoState.currentProtocol == .unknown {
                        markHostProtocol(protoState, protocol: .h1, hostLabel: authority)
                    }
                    markGood(conn)
                } else {
                    // H2 route (or proxied H1 route, or initial unknown probe via URLSession ALPN)
                    validator = try await HttpRangeTransport.streamRangeViaPooledSession(
                        session: conn.session,
                        delegate: conn.delegate,
                        url: urlString,
                        start: start,
                        end: end,
                        headers: headers,
                        timeout: timeout,
                        onStatusCode: { [weak self] status in
                            if status == 429 || status == 408 || status >= 500 {
                                self?.notePressure(conn: conn, statusCode: status)
                            }
                        },
                        onMetrics: { [weak self] negotiated in
                            guard let self else { return }
                            let actual: HostProtocol = negotiated == "HTTP/2" ? .h2 : .h1
                            if protocolMode != .h1 && !(forceH1 && protoState.currentProtocol == .h2) {
                                // Once H1 is learned, stay H1 unless forced differently
                                if protoState.currentProtocol == .unknown || (protoState.currentProtocol == .h2 && actual == .h1) {
                                    self.markHostProtocol(protoState, protocol: actual, hostLabel: authority)
                                }
                            }
                            if actual == .h1 {
                                self.markH1Active(conn)
                            } else {
                                self.markH1Inactive(conn)
                            }
                        }
                    ) { [weak self] chunk in
                        if !chunk.isEmpty {
                            self?.noteRead(conn: conn, bytes: chunk.count)
                        }
                        try await onData(chunk)
                    }

                    markGood(conn)
                    if protoState.currentProtocol == .h2 {
                        noteSuccess(taskId: taskId)
                    }
                }

                releaseConn(conn)
                let label = (useH1Path || protoState.currentProtocol == .h1) ? "HTTP/1.1"
                    : (protoState.currentProtocol == .h2 ? "HTTP/2" : "HTTP/1.1")
                return (label, validator)
            } catch is CancellationError {
                releaseConn(conn)
                throw CancellationError()
            } catch {
                let isReadTimeout: Bool = {
                    if let rt = error as? RangeTransportError, case .readTimeout = rt { return true }
                    return false
                }()
                let isConnFailure: Bool = {
                    if let rt = error as? RangeTransportError { return rt.isConnectionFailure }
                    return RetryPolicy.isTransportIo(error)
                }()

                if attempt == 0 && protoState.currentProtocol == .unknown && isConnFailure && canFallbackToH1(protoState) {
                    firstError = error
                    markBad(conn, connectionLevel: true)
                    releaseConn(conn)
                    continue
                }

                if attempt == 1 && protoState.currentProtocol == .unknown {
                    recordProbeFailure(protoState)
                }

                if isReadTimeout {
                    noteReadTimeout(conn: conn)
                } else {
                    markBad(conn, connectionLevel: isConnFailure)
                }
                releaseConn(conn)
                throw firstError ?? error
            }
        }

        throw firstError ?? RangeTransportError.connectionClosed("协议探测失败")
    }

    // MARK: - Protocol State Management

    private func effectiveUseProxy(uri: URL?, useSystemProxy: Bool) -> Bool {
        if useSystemProxy { return true }
        guard let host = uri?.host?.lowercased() else { return false }
        return host.contains("mypikpak") || host.contains("pikpak")
    }

    private func authorityOf(uri: URL?, fallback: String) -> String {
        guard let uri, let host = uri.host else { return fallback }
        if let port = uri.port { return "\(host):\(port)" }
        return host
    }

    private func protocolKeyFor(uri: URL?, fallbackHost: String, useProxy: Bool, preference: PanProtocolMode) -> String {
        let base: String
        if let uri, let scheme = uri.scheme?.lowercased() {
            let auth = authorityOf(uri: uri, fallback: fallbackHost)
            base = "\(scheme)://\(auth)|\(useProxy ? "proxy" : "direct")"
        } else {
            base = "\(fallbackHost)|\(useProxy ? "proxy" : "direct")"
        }
        switch preference {
        case .h1: return base + "|h1"
        case .h2: return base + "|h2"
        case .auto: return base
        }
    }

    private func protocolStateFor(key: String) -> HostProtocolState {
        let lower = key.lowercased()
        return gate.withLock {
            if let existing = hostProtocols[lower] { return existing }
            let created = HostProtocolState(key: key)
            hostProtocols[lower] = created
            return created
        }
    }

    private func canFallbackToH1(_ state: HostProtocolState) -> Bool {
        let now = AdaptiveTuning.nowTicks()
        return state.sync.withLock {
            state.proto == .unknown && now >= state.cooldownUntilTicks
        }
    }

    private func recordProbeFailure(_ state: HostProtocolState) {
        let now = AdaptiveTuning.nowTicks()
        state.sync.withLock {
            state.probeFailures += 1
            let baseTicks = state.lastProbeTicks > 0
                ? max(AdaptiveTuning.ticksPerSecond, now - state.lastProbeTicks)
                : AdaptiveTuning.ticksPerSecond
            state.cooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: state.probeFailures, baseTicks: baseTicks)
            state.lastProbeTicks = now
        }
    }

    private func markHostProtocol(_ state: HostProtocolState, protocol newProto: HostProtocol, hostLabel: String) {
        var oldProto: HostProtocol = .unknown
        var logMsg: String?

        let changed: Bool = state.sync.withLock {
            oldProto = state.proto
            if oldProto == newProto { return false }
            // Once H1 is learned, do not flip back to H2 on auto
            if oldProto == .h1 && newProto == .h2 { return false }
            state.proto = newProto
            state.probeFailures = 0
            state.cooldownUntilTicks = 0
            state.lastProbeTicks = AdaptiveTuning.nowTicks()
            if state.lastLoggedProtocol != newProto && newProto != .unknown {
                state.lastLoggedProtocol = newProto
                let tag = newProto == .h1 ? "[h1] " : "[h2] "
                let detail = newProto == .h1 ? "HTTP/1.1（H1 路线）" : "HTTP/2"
                logMsg = "\(tag)\(hostLabel.isEmpty ? state.key : hostLabel) 协议识别：\(detail)"
            }
            return true
        }

        guard changed else { return }
        if let logMsg { Self.writeLog(logMsg) }

        var affectedTasks: [String] = []
        gate.withLock {
            for pool in pools.values where pool.protocolState === state {
                let st = stateOfLocked(pool.taskId)
                st.sync.withLock {
                    switch oldProto {
                    case .unknown:
                        st.unknownPoolCount = max(0, st.unknownPoolCount - 1)
                    case .h1:
                        st.h1PoolCount = max(0, st.h1PoolCount - 1)
                        if st.h1PoolCount <= 0 {
                            st.h1Initialized = false
                            st.h1InitializedPoolCount = 0
                            st.h1DesiredConnections = 0
                            st.h1TrialActive = false
                            st.h1TrialBytes = 0
                            st.h1TrialSamples = 0
                            st.h1TrialFailures = 0
                            st.h1ActiveStreams = 0
                            st.h1FailureCount = 0
                            st.h1FailureWindowStartTicks = 0
                            st.h1IdleSinceTicks = 0
                            st.h1ShrinkCooldownUntilTicks = 0
                        }
                    case .h2:
                        st.h2PoolCount = max(0, st.h2PoolCount - 1)
                    }

                    switch newProto {
                    case .h1:
                        st.h1PoolCount += 1
                        st.h1IdleSinceTicks = 0
                        st.h1FailureCount = 0
                        st.h1FailureWindowStartTicks = 0
                        st.h1TrialFailures = 0
                        ensureH1InitializedLocked(st)
                    case .h2:
                        st.h2PoolCount += 1
                        ensureH2InitializedLocked(st)
                    case .unknown:
                        st.unknownPoolCount += 1
                    }
                }
                if !affectedTasks.contains(pool.taskId) {
                    affectedTasks.append(pool.taskId)
                }
            }
        }

        for tid in affectedTasks {
            enforceTarget(taskId: tid)
        }
    }

    // MARK: - Pool & Task State Helpers

    private func stateOf(_ taskId: String) -> TaskState {
        gate.withLock { stateOfLocked(taskId) }
    }

    private func stateOfLocked(_ taskId: String) -> TaskState {
        if let existing = taskStates[taskId] { return existing }
        let created = TaskState()
        created.maxConnectionsForTask = Self.maxConnections
        taskStates[taskId] = created
        return created
    }

    private func poolOf(host: String, taskId: String, protocolKey: String, useProxy: Bool) -> PoolState {
        let key = "\(taskId)|\(host)|\(protocolKey)"
        return gate.withLock {
            if let existing = pools[key] { return existing }

            let lowerPKey = protocolKey.lowercased()
            let protoState: HostProtocolState
            if let existingProto = hostProtocols[lowerPKey] {
                protoState = existingProto
            } else {
                let createdProto = HostProtocolState(key: protocolKey)
                hostProtocols[lowerPKey] = createdProto
                protoState = createdProto
            }

            let pool = PoolState(key: key, host: host, taskId: taskId, useProxy: useProxy, protocolState: protoState)
            let st = stateOfLocked(taskId)
            let proto = protoState.currentProtocol

            let (initial, maxPer): (Int, Int) = st.sync.withLock {
                switch proto {
                case .h1:
                    st.h1PoolCount += 1
                    ensureH1InitializedLocked(st)
                case .h2:
                    st.h2PoolCount += 1
                    ensureH2InitializedLocked(st)
                case .unknown:
                    st.unknownPoolCount += 1
                }
                return (
                    desiredConnectionsForPoolLocked(st, protocol: proto),
                    maxConnectionsPerPoolLocked(st, protocol: proto)
                )
            }

            let createCount = max(1, min(initial, maxPer))
            for _ in 0..<createCount {
                pool.conns.append(createConn(pool: pool))
            }
            pools[key] = pool
            return pool
        }
    }

    private func createConn(pool: PoolState) -> Conn {
        let delegate = URLSessionStreamDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 0
        if !pool.useProxy {
            cfg.connectionProxyDictionary = [:]
        }
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        return Conn(session: session, delegate: delegate, host: pool.host, taskId: pool.taskId, pool: pool)
    }

    private func maxConnectionsForTaskLocked(_ st: TaskState) -> Int {
        max(1, Self.maxConnections)
    }

    private func targetStreamsPerPoolLocked(_ st: TaskState) -> Int {
        let total = max(1, st.targetStreams)
        let p = max(1, st.poolCount)
        return max(1, (total + p - 1) / p)
    }

    private func h2PoolCountForSplitLocked(_ st: TaskState) -> Int {
        st.h2PoolCount > 0 ? st.h2PoolCount : max(1, st.poolCount)
    }

    private func h2TargetStreamsLocked(_ st: TaskState) -> Int {
        let total = max(1, st.targetStreams)
        guard st.h2PoolCount > 0 else { return total }
        let per = targetStreamsPerPoolLocked(st)
        return Int(min(Int64(total), max(1, Int64(per) * Int64(st.h2PoolCount))))
    }

    private func h1TargetStreamsLocked(_ st: TaskState) -> Int {
        guard st.h1PoolCount > 0 else { return 0 }
        return AdaptiveTuning.h1TargetConnections(streamsPerPool: targetStreamsPerPoolLocked(st), pools: st.h1PoolCount)
    }

    private func h1InitialDesiredLocked(_ st: TaskState) -> Int {
        let p = max(1, st.h1PoolCount)
        return AdaptiveTuning.h1InitialTcpCount(streamsPerPool: targetStreamsPerPoolLocked(st), pools: p)
    }

    private func h1DesiredConnectionsLocked(_ st: TaskState) -> Int {
        guard st.h1PoolCount > 0 else { return 0 }
        let target = max(st.h1PoolCount, h1TargetStreamsLocked(st))
        return AdaptiveTuning.clamp(st.h1DesiredConnections, min: st.h1PoolCount, max: target)
    }

    private func desiredConnectionsLocked(_ st: TaskState) -> Int {
        let maxConn = maxConnectionsForTaskLocked(st)
        let minConn = h2PoolCountForSplitLocked(st)
        return AdaptiveTuning.clamp(st.desiredConnections, min: min(minConn, maxConn), max: maxConn)
    }

    private func maxConnectionsPerPoolLocked(_ st: TaskState, protocol proto: HostProtocol) -> Int {
        if proto == .h1 {
            return max(1, targetStreamsPerPoolLocked(st))
        }
        let total = maxConnectionsForTaskLocked(st)
        let p = h2PoolCountForSplitLocked(st)
        return max(1, (total + p - 1) / p)
    }

    private func desiredConnectionsForPoolLocked(_ st: TaskState, protocol proto: HostProtocol) -> Int {
        if proto == .h1 {
            let p = max(1, st.h1PoolCount)
            let desired = h1DesiredConnectionsLocked(st)
            let per = (desired + p - 1) / p
            let maxPer = targetStreamsPerPoolLocked(st)
            return AdaptiveTuning.clamp(per, min: 1, max: maxPer)
        }
        let p = h2PoolCountForSplitLocked(st)
        let total = desiredConnectionsLocked(st)
        let per = (total + p - 1) / p
        let maxPer = maxConnectionsPerPoolLocked(st, protocol: .h2)
        return AdaptiveTuning.clamp(per, min: 1, max: maxPer)
    }

    private func ensureH2InitializedLocked(_ st: TaskState) {
        let h2Streams = max(1, h2TargetStreamsLocked(st))
        let maxConn = maxConnectionsForTaskLocked(st)
        if st.desiredConnections < 1 {
            st.desiredConnections = AdaptiveTuning.initialTcpCount(maxConnections: maxConn, streams: h2Streams)
        }
        let minConn = max(1, st.h2PoolCount)
        st.desiredConnections = AdaptiveTuning.clamp(st.desiredConnections, min: min(minConn, maxConn), max: maxConn)
    }

    private func ensureH1InitializedLocked(_ st: TaskState) {
        guard st.h1PoolCount > 0 else { return }
        let target = max(st.h1PoolCount, h1TargetStreamsLocked(st))
        let initial = h1InitialDesiredLocked(st)
        if !st.h1Initialized {
            st.h1DesiredConnections = initial
            st.h1Initialized = true
            st.h1InitializedPoolCount = st.h1PoolCount
            st.h1IdleSinceTicks = 0
            st.h1FailureCount = 0
            st.h1FailureWindowStartTicks = 0
            st.h1TrialFailures = 0
        } else if st.h1PoolCount > st.h1InitializedPoolCount {
            if st.h1DesiredConnections < initial { st.h1DesiredConnections = initial }
            st.h1InitializedPoolCount = st.h1PoolCount
            st.h1IdleSinceTicks = 0
        }
        if st.throttleActive {
            let preTarget = st.preThrottleH1TargetStreams > 0 ? st.preThrottleH1TargetStreams : max(1, st.preThrottleStreams)
            let preDesired = st.preThrottleH1DesiredConnections > 0 ? st.preThrottleH1DesiredConnections : initial
            st.h1DesiredConnections = AdaptiveTuning.scaledTcpTarget(
                preTcp: preDesired,
                preStreams: preTarget,
                newStreams: target,
                maxConnections: target
            )
        }
        st.h1DesiredConnections = AdaptiveTuning.clamp(st.h1DesiredConnections, min: st.h1PoolCount, max: target)
    }

    private func streamsPerConnectionNow(pool: PoolState) -> Int {
        guard pool.protocolState.currentProtocol == .h2 else { return 1 }
        let st = stateOf(pool.taskId)
        return st.sync.withLock {
            let p = max(1, st.poolCount)
            let h2P = st.h2PoolCount > 0 ? st.h2PoolCount : p
            let streams = max(1, st.targetStreams)
            let perPool = max(1, (streams + p - 1) / p)
            let maxConn = maxConnectionsForTaskLocked(st)
            let desired = AdaptiveTuning.clamp(st.desiredConnections, min: min(h2P, maxConn), max: maxConn)
            let conns = max(1, (desired + h2P - 1) / h2P)
            let perConn = max(1, (perPool + conns - 1) / conns)
            let brake = max(1, st.limitPerConn)
            return min(perConn, brake)
        }
    }

    private func retireFailureThreshold(conn: Conn) -> Int {
        guard conn.pool.protocolState.currentProtocol == .h2 else { return 1 }
        let st = stateOf(conn.taskId)
        let limit = st.sync.withLock { st.limitPerConn }
        return AdaptiveTuning.retireFailureThreshold(streamsPerConnection: limit)
    }

    // MARK: - Wait-Free Acquire / Release / Grow / Trim / Revive

    private func acquireConn(host: String, taskId: String, protocolKey: String, useProxy: Bool) async throws -> Conn {
        let pool = poolOf(host: host, taskId: taskId, protocolKey: protocolKey, useProxy: useProxy)
        let st = stateOf(taskId)
        var waitMs = 50

        while true {
            try Task.checkCancellation()

            // Run periodic adaptive control at most once every 200ms per task
            let now = AdaptiveTuning.nowTicks()
            let shouldTick: Bool = st.sync.withLock {
                if now - st.lastAcquireTickTicks >= AdaptiveTuning.ticksPerMillisecond * 200 {
                    st.lastAcquireTickTicks = now
                    return true
                }
                return false
            }
            if shouldTick {
                tuneH2Connections(taskId: taskId)
                tuneH1Connections(taskId: taskId)
                maybeProbeUp(taskId: taskId)
                maybeReviveAll()
                maybeReportPool(pool: pool, taskId: taskId)
            }

            let limit = streamsPerConnectionNow(pool: pool)
            let isH1 = pool.protocolState.currentProtocol == .h1
            let snapshot: [Conn] = gate.withLock { pool.conns }

            // Wait-free scan for an available slot (prefer least-loaded H2 conn)
            var bestConn: Conn? = nil
            var bestLoad = Int.max
            for c in snapshot {
                let (avail, load): (Bool, Int) = c.sync.withLock {
                    if c.retired || c.draining || c.inFlight >= limit { return (false, Int.max) }
                    return (true, c.inFlight)
                }
                if avail && load < bestLoad {
                    bestLoad = load
                    bestConn = c
                    if load == 0 { break }
                }
            }

            if let candidate = bestConn {
                let taken: Bool = candidate.sync.withLock {
                    if candidate.retired || candidate.draining || candidate.inFlight >= limit {
                        return false
                    }
                    candidate.inFlight += 1
                    if isH1 { candidate.h1Active = true }
                    return true
                }
                if taken {
                    if isH1 {
                        st.sync.withLock { st.h1ActiveStreams += 1 }
                    }
                    return candidate
                }
            }

            if growPool(pool) {
                waitMs = 50
                signalPool(pool)
                continue
            }

            if reviveOneInPool(pool) {
                waitMs = 50
                signalPool(pool)
                continue
            }

            // Wait for slot release signal OR backoff timeout
            let currentWait = waitMs
            await waitForPoolSignal(pool: pool, timeoutMs: currentWait)
            waitMs = min(500, waitMs * 2)
        }
    }

    private func waitForPoolSignal(pool: PoolState, timeoutMs: Int) async {
        let waiterId = UUID()
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
            let cont: CheckedContinuation<Void, Never>? = self.gate.withLock {
                guard let idx = pool.waiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
                return pool.waiters.remove(at: idx).cont
            }
            cont?.resume()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.gate.withLock {
                    if Task.isCancelled {
                        cont.resume()
                    } else {
                        pool.waiters.append((waiterId, cont))
                    }
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<Void, Never>? = self.gate.withLock {
                guard let idx = pool.waiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
                return pool.waiters.remove(at: idx).cont
            }
            cont?.resume()
        }
        timeoutTask.cancel()
    }

    private func signalPool(_ pool: PoolState) {
        let toWake: CheckedContinuation<Void, Never>? = gate.withLock {
            pool.waiters.isEmpty ? nil : pool.waiters.removeFirst().cont
        }
        toWake?.resume()
    }

    private func countUsableLocked(_ pool: PoolState) -> Int {
        var n = 0
        for c in pool.conns {
            let ok = c.sync.withLock { !c.retired && !c.draining }
            if ok { n += 1 }
        }
        return n
    }

    private func growPool(_ pool: PoolState) -> Bool {
        let st = stateOf(pool.taskId)
        let proto = pool.protocolState.currentProtocol
        let (desired, maxPer): (Int, Int) = st.sync.withLock {
            (desiredConnectionsForPoolLocked(st, protocol: proto), maxConnectionsPerPoolLocked(st, protocol: proto))
        }
        var toDispose: [Conn] = []
        let grew: Bool = gate.withLock {
            var usable = countUsableLocked(pool)
            if usable >= desired { return false }

            // First un-drain any draining connections
            for c in pool.conns where usable < desired {
                let recovered = c.sync.withLock { () -> Bool in
                    if c.retired || !c.draining { return false }
                    c.draining = false
                    return true
                }
                if recovered { usable += 1 }
            }
            if usable >= desired { return true }

            if pool.conns.count >= maxPer {
                for i in stride(from: pool.conns.count - 1, through: 0, by: -1) {
                    let c = pool.conns[i]
                    let canRemove = c.sync.withLock { (c.draining || c.retired) && c.inFlight == 0 }
                    if canRemove {
                        toDispose.append(pool.conns.remove(at: i))
                    }
                }
                if pool.conns.count >= maxPer { return false }
            }

            pool.conns.append(createConn(pool: pool))
            return true
        }
        for c in toDispose { c.dispose() }
        return grew
    }

    private func reviveOneInPool(_ pool: PoolState) -> Bool {
        let st = stateOf(pool.taskId)
        let proto = pool.protocolState.currentProtocol
        let desired = st.sync.withLock { desiredConnectionsForPoolLocked(st, protocol: proto) }
        var deadConn: Conn? = nil

        let revived: Bool = gate.withLock {
            guard countUsableLocked(pool) < desired else { return false }
            for i in 0..<pool.conns.count {
                let old = pool.conns[i]
                let canRevive = old.sync.withLock { !old.draining && old.retired && old.inFlight == 0 }
                if canRevive {
                    pool.conns[i] = createConn(pool: pool)
                    deadConn = old
                    return true
                }
            }
            return false
        }
        deadConn?.dispose()
        return revived
    }

    private func trimPoolLocked(_ pool: PoolState, toDispose: inout [Conn]) {
        let st = stateOfLocked(pool.taskId)
        let proto = pool.protocolState.currentProtocol
        let desired = max(1, st.sync.withLock { desiredConnectionsForPoolLocked(st, protocol: proto) })

        var usable = countUsableLocked(pool)
        if usable < desired {
            for c in pool.conns where usable < desired {
                let restored = c.sync.withLock { () -> Bool in
                    if c.retired || !c.draining { return false }
                    c.draining = false
                    return true
                }
                if restored { usable += 1 }
            }
        }

        if usable > desired {
            for i in stride(from: pool.conns.count - 1, through: 0, by: -1) where usable > desired {
                let c = pool.conns[i]
                let marked = c.sync.withLock { () -> Bool in
                    if c.retired || c.draining { return false }
                    c.draining = true
                    return true
                }
                if marked { usable -= 1 }
            }
        }

        for i in stride(from: pool.conns.count - 1, through: 0, by: -1) {
            let c = pool.conns[i]
            let removeNow = c.sync.withLock { c.draining && c.inFlight == 0 }
            if removeNow {
                toDispose.append(pool.conns.remove(at: i))
            }
        }
    }

    private func enforceTarget(taskId: String) {
        var toDispose: [Conn] = []
        gate.withLock {
            for pool in pools.values where pool.taskId == taskId {
                trimPoolLocked(pool, toDispose: &toDispose)
            }
        }
        for c in toDispose { c.dispose() }
    }

    private func maybeReviveAll() {
        let now = AdaptiveTuning.nowTicks()
        let run: Bool = gate.withLock {
            if now - lastReviveTicks < AdaptiveTuning.ticksPerSecond { return false }
            lastReviveTicks = now
            return true
        }
        guard run else { return }
        watchConnectionThroughput()
        reviveAll()
    }

    private func reviveAll() {
        var toDispose: [Conn] = []
        gate.withLock {
            for pool in pools.values where !pool.conns.isEmpty {
                trimPoolLocked(pool, toDispose: &toDispose)
                let st = stateOfLocked(pool.taskId)
                let proto = pool.protocolState.currentProtocol
                let desired = st.sync.withLock { desiredConnectionsForPoolLocked(st, protocol: proto) }
                var usable = countUsableLocked(pool)

                for i in stride(from: pool.conns.count - 1, through: 0, by: -1) {
                    let old = pool.conns[i]
                    let (isDraining, isRetired, inflight) = old.sync.withLock { (old.draining, old.retired, old.inFlight) }
                    if isDraining {
                        if inflight == 0 {
                            toDispose.append(pool.conns.remove(at: i))
                        }
                        continue
                    }
                    if !isRetired || inflight > 0 { continue }
                    if usable < desired {
                        pool.conns[i] = createConn(pool: pool)
                        usable += 1
                        toDispose.append(old)
                    } else {
                        toDispose.append(pool.conns.remove(at: i))
                    }
                }
            }
        }
        for c in toDispose { c.dispose() }
    }

    private func markH1Active(_ conn: Conn) {
        let added: Bool = conn.sync.withLock {
            if conn.h1Active { return false }
            conn.h1Active = true
            return true
        }
        if added {
            let st = stateOf(conn.taskId)
            st.sync.withLock { st.h1ActiveStreams += 1 }
        }
    }

    private func markH1Inactive(_ conn: Conn) {
        let removed: Bool = conn.sync.withLock {
            if !conn.h1Active { return false }
            conn.h1Active = false
            return true
        }
        if removed {
            let st = stateOf(conn.taskId)
            st.sync.withLock { st.h1ActiveStreams = max(0, st.h1ActiveStreams - 1) }
        }
    }

    private func releaseConn(_ conn: Conn) {
        var released = false
        var wasH1 = false
        var retiredNow = false
        let threshold = retireFailureThreshold(conn: conn)

        conn.sync.withLock {
            if conn.inFlight > 0 {
                conn.inFlight -= 1
                released = true
                wasH1 = conn.h1Active
                conn.h1Active = false
            }
            if conn.inFlight == 0 && !conn.retired && conn.failures >= threshold {
                conn.retired = true
                retiredNow = true
            }
        }

        if released && wasH1 {
            let st = stateOf(conn.taskId)
            st.sync.withLock { st.h1ActiveStreams = max(0, st.h1ActiveStreams - 1) }
        }
        if released {
            signalPool(conn.pool)
        }
        if retiredNow {
            if conn.pool.protocolState.currentProtocol == .h1 {
                noteH1ConnectionFailure(taskId: conn.taskId)
            } else {
                stepDown(conn: conn)
            }
        }
    }

    private func markGood(_ conn: Conn) {
        conn.sync.withLock {
            if !conn.retired { conn.failures = 0 }
        }
    }

    private func markBad(_ conn: Conn, connectionLevel: Bool = false) {
        let proto = conn.pool.protocolState.currentProtocol
        let threshold = retireFailureThreshold(conn: conn)
        let (shouldPressure, shouldRetire): (Bool, Bool) = conn.sync.withLock {
            if conn.retired { return (false, false) }
            conn.failures += 1
            let p = (proto == .h2) && (conn.failures >= 2 || connectionLevel)
            let r = connectionLevel || conn.failures >= threshold
            if r { conn.retired = true }
            return (p, r)
        }

        if shouldPressure {
            notePressure(conn: conn, statusCode: 0)
        }
        if shouldRetire {
            if proto == .h2 {
                stepDown(conn: conn)
            } else {
                noteH1ConnectionFailure(taskId: conn.taskId)
            }
        }
    }

    private func noteRead(conn: Conn, bytes: Int) {
        let b = Int64(bytes)
        conn.sync.withLock { conn.bytesIn += b }
        let st = stateOf(conn.taskId)
        let proto = conn.pool.protocolState.currentProtocol
        st.sync.withLock {
            switch proto {
            case .h1:
                st.h1WireBytes += b
            case .h2:
                st.wireBytes += b
            case .unknown:
                st.wireBytes += b
                st.h1WireBytes += b
            }
        }
    }

    private func noteReadTimeout(conn: Conn) {
        guard conn.pool.protocolState.currentProtocol == .h1 else {
            markBad(conn, connectionLevel: false)
            return
        }
        markBad(conn, connectionLevel: true)
    }

    // MARK: - Adaptive Controllers (H2 + H1)

    private func applyPressureLocked(_ st: TaskState, now: Int64) {
        if now < st.growthCooldownUntilTicks { return }
        st.successSinceRetire = 0
        st.lastStepDownTicks = now
        let cur = st.limitPerConn
        let next = AdaptiveTuning.halveDown(current: cur)
        if next < cur { st.limitPerConn = next }
        if st.perConnCeiling <= 0 || next < st.perConnCeiling {
            st.perConnCeiling = next
        }
        st.growthFailureStreak += 1
        let baseTicks = max(AdaptiveTuning.ticksPerSecond, st.trialStartTicks > 0 ? (now - st.trialStartTicks) : AdaptiveTuning.ticksPerSecond)
        st.growthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: st.growthFailureStreak, baseTicks: baseTicks)
    }

    private func stepDown(conn: Conn) {
        guard conn.pool.protocolState.currentProtocol == .h2 else { return }
        let st = stateOf(conn.taskId)
        let now = AdaptiveTuning.nowTicks()
        st.sync.withLock { applyPressureLocked(st, now: now) }
    }

    private func notePressure(conn: Conn, statusCode: Int) {
        let proto = conn.pool.protocolState.currentProtocol
        let st = stateOf(conn.taskId)
        let now = AdaptiveTuning.nowTicks()
        var logMsg: String?

        st.sync.withLock {
            if proto == .h1 {
                if st.h1PoolCount <= 0 || st.throttleActive { return }
                if now < st.h1GrowthCooldownUntilTicks { return }
                if st.h1TrialActive {
                    st.h1DesiredConnections = st.h1TrialFromConnections
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                }
                st.h1TrialFailures = 0
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = now
                st.h1IdleSinceTicks = 0
                let cur = h1DesiredConnectionsLocked(st)
                let minConn = max(1, st.h1PoolCount)
                let next = max(minConn, AdaptiveTuning.halveDown(current: cur))
                if next < cur {
                    st.h1DesiredConnections = next
                    logMsg = "[h1] 服务端压力（HTTP \(statusCode)）：TCP 目标 \(cur)→\(next)"
                }
                st.h1GrowthFailureStreak += 1
                let baseTicks = st.h1LastTuneTicks > 0 ? max(AdaptiveTuning.ticksPerSecond, now - st.h1LastTuneTicks) : AdaptiveTuning.ticksPerSecond
                st.h1GrowthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: st.h1GrowthFailureStreak, baseTicks: baseTicks)
            } else if proto == .h2 {
                applyPressureLocked(st, now: now)
            }
        }

        if let logMsg { Self.writeLog(logMsg) }
        if proto == .h1 { enforceTarget(taskId: conn.taskId) }
    }

    private func noteH1ConnectionFailure(taskId: String) {
        let st = stateOf(taskId)
        let now = AdaptiveTuning.nowTicks()
        var logMsg: String?
        var enforce = false

        st.sync.withLock {
            guard st.h1PoolCount > 0 else { return }
            let window = AdaptiveTuning.h1ObservationWindowTicks(baselineSamples: st.h1BaselineSamples)
            if st.h1FailureWindowStartTicks == 0 || now - st.h1FailureWindowStartTicks >= window {
                st.h1FailureWindowStartTicks = now
                st.h1FailureCount = 0
            }
            st.h1FailureCount += 1
            if st.h1TrialActive { st.h1TrialFailures += 1 }
            let cur = h1DesiredConnectionsLocked(st)
            let threshold = AdaptiveTuning.h1FailurePressureThreshold(desiredConnections: cur)

            if st.h1TrialActive && st.h1TrialFailures >= threshold {
                let back = st.h1TrialFromConnections
                st.h1TrialActive = false
                st.h1TrialBytes = 0
                st.h1TrialSamples = 0
                st.h1TrialFailures = 0
                st.h1DesiredConnections = back
                st.h1GrowthFailureStreak += 1
                st.h1GrowthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: st.h1GrowthFailureStreak, baseTicks: window)
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = now
                st.h1IdleSinceTicks = 0
                enforce = true
                logMsg = "[h1] 连接自适应：试探期间连接失败 \(threshold) 条，回退到 \(back)"
            } else if st.h1FailureCount >= threshold && now >= st.h1GrowthCooldownUntilTicks {
                if st.h1TrialActive {
                    st.h1DesiredConnections = st.h1TrialFromConnections
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                    st.h1TrialFailures = 0
                }
                let minConn = max(1, st.h1PoolCount)
                let next = max(minConn, AdaptiveTuning.halveDown(current: cur))
                if next < cur {
                    st.h1DesiredConnections = next
                    logMsg = "[h1] 连接失败压力（\(st.h1FailureCount) 条/窗口）：TCP 目标 \(cur)→\(next)"
                }
                st.h1FailureCount = 0
                st.h1FailureWindowStartTicks = now
                st.h1GrowthFailureStreak += 1
                st.h1GrowthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: st.h1GrowthFailureStreak, baseTicks: window)
                st.h1IdleSinceTicks = 0
                enforce = true
            }
        }

        if let logMsg { Self.writeLog(logMsg) }
        if enforce { enforceTarget(taskId: taskId) }
    }

    private func noteSuccess(taskId: String) {
        let st = stateOf(taskId)
        let now = AdaptiveTuning.nowTicks()
        st.sync.withLock {
            guard st.h2PoolCount > 0, !st.throttleActive, st.suppressRetire == 0, !st.trialActive else { return }
            guard st.perConnCeiling > 0, now >= st.growthCooldownUntilTicks else { return }
            st.successSinceRetire += 1
            let threshold = max(1, st.limitPerConn)
            guard st.successSinceRetire >= threshold else { return }
            st.successSinceRetire = 0
            let cap = min(h2TargetStreamsLocked(st), st.perConnCeiling)
            let next = AdaptiveTuning.nextPerConnLimit(current: st.limitPerConn, maxStreams: max(1, cap))
            if next > st.limitPerConn { st.limitPerConn = next }
        }
    }

    private func maybeProbeUp(taskId: String) {
        let st = stateOf(taskId)
        let now = AdaptiveTuning.nowTicks()
        var logMsg: String?
        st.sync.withLock {
            guard st.h2PoolCount > 0, !st.throttleActive, st.suppressRetire == 0, !st.trialActive else { return }
            guard now >= st.growthCooldownUntilTicks else { return }
            let target = h2TargetStreamsLocked(st)
            let ceiling = st.perConnCeiling
            guard ceiling > 0, ceiling < target, st.limitPerConn >= ceiling else { return }
            let nextCeiling = AdaptiveTuning.nextPerConnLimit(current: ceiling, maxStreams: target)
            if nextCeiling > ceiling {
                st.perConnCeiling = nextCeiling
                st.growthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(
                    failures: max(1, st.growthFailureStreak),
                    baseTicks: AdaptiveTuning.ticksPerSecond
                )
                logMsg = "[h2] 每连接上限试探升到 \(nextCeiling) 流/连接"
            }
        }
        if let logMsg { Self.writeLog(logMsg) }
    }

    private func updateH2BaselineLocked(_ st: TaskState, bps: Double) {
        guard bps > 0 else { return }
        st.baselineSamples += 1
        let delta = bps - st.baselineBps
        st.baselineBps += delta / Double(st.baselineSamples)
        if st.baselineSamples > 1 {
            let delta2 = bps - st.baselineBps
            st.baselineVariance = ((st.baselineVariance * Double(st.baselineSamples - 1)) + delta * delta2) / Double(st.baselineSamples)
            if st.baselineVariance < 0 { st.baselineVariance = 0 }
        } else {
            st.baselineVariance = 0
        }
        if bps > st.peakBps { st.peakBps = bps }
    }

    private func updateH1BaselineLocked(_ st: TaskState, bps: Double) {
        guard bps > 0 else { return }
        st.h1BaselineSamples += 1
        let delta = bps - st.h1BaselineBps
        st.h1BaselineBps += delta / Double(st.h1BaselineSamples)
        if st.h1BaselineSamples > 1 {
            let delta2 = bps - st.h1BaselineBps
            st.h1BaselineVariance = ((st.h1BaselineVariance * Double(st.h1BaselineSamples - 1)) + delta * delta2) / Double(st.h1BaselineSamples)
            if st.h1BaselineVariance < 0 { st.h1BaselineVariance = 0 }
        } else {
            st.h1BaselineVariance = 0
        }
    }

    private func tuneH2Connections(taskId: String) {
        let st = stateOf(taskId)
        var logMsg: String?
        var enforce = false

        st.sync.withLock {
            guard st.h2PoolCount > 0 else { return }
            if st.throttleActive || st.suppressRetire > 0 {
                if st.trialActive {
                    st.desiredConnections = st.trialFromConnections
                    st.trialActive = false
                    st.trialForBandwidth = false
                    st.trialBytes = 0
                    st.trialSamples = 0
                    enforce = true
                }
                return
            }

            let now = AdaptiveTuning.nowTicks()
            if st.lastTuneTicks == 0 {
                st.lastTuneTicks = now
                return
            }
            let elapsed = now - st.lastTuneTicks
            guard elapsed >= AdaptiveTuning.ticksPerSecond else { return }
            let bytes = st.wireBytes
            st.wireBytes = 0
            st.lastTuneTicks = now

            let bps = Double(bytes) * Double(AdaptiveTuning.ticksPerSecond) / Double(max(1, elapsed))
            st.lastBps = bps
            let cur = desiredConnectionsLocked(st)
            let maxConn = maxConnectionsForTaskLocked(st)
            let h2Target = h2TargetStreamsLocked(st)

            if st.trialActive {
                st.trialBytes += bytes
                st.trialSamples += 1
                guard st.trialSamples >= 3 else { return }
                let trialElapsed = max(1, now - st.trialStartTicks)
                let trialBps = Double(st.trialBytes) * Double(AdaptiveTuning.ticksPerSecond) / Double(trialElapsed)
                let std = sqrt(max(0, st.baselineVariance))
                let bwTrial = st.trialForBandwidth
                let improved = bwTrial
                    ? (trialBps > st.trialStartBps + std)
                    : AdaptiveTuning.improved(trialMean: trialBps, baselineMean: st.baselineBps, baselineStdDev: std)

                if improved {
                    st.trialActive = false
                    st.trialForBandwidth = false
                    st.trialBytes = 0
                    st.trialSamples = 0
                    if bwTrial {
                        st.tcpScaleFailures = 0
                        st.tcpScaleCooldownUntilTicks = now + max(AdaptiveTuning.ticksPerSecond, trialElapsed)
                    } else if st.perConnCeiling <= 0 {
                        st.growthFailureStreak = 0
                        st.growthCooldownUntilTicks = 0
                    } else {
                        st.growthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: max(1, st.growthFailureStreak), baseTicks: AdaptiveTuning.ticksPerSecond)
                    }
                    updateH2BaselineLocked(st, bps: trialBps)
                    logMsg = String(
                        format: "[h2] 连接自适应：TCP %d→%d %@（吞吐 %.1f→%.1f MB/s）",
                        st.trialFromConnections, cur, bwTrial ? "带宽有效" : "有效",
                        st.trialStartBps / 1_048_576.0, trialBps / 1_048_576.0
                    )
                } else {
                    let back = st.trialFromConnections
                    st.trialActive = false
                    st.trialForBandwidth = false
                    st.trialBytes = 0
                    st.trialSamples = 0
                    st.desiredConnections = back
                    let baseTicks = max(AdaptiveTuning.ticksPerSecond, trialElapsed)
                    if bwTrial {
                        st.tcpScaleFailures += 1
                        st.tcpScaleCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: st.tcpScaleFailures, baseTicks: baseTicks)
                        if st.tcpScaleFailures >= 2 { st.tcpScaleCeiling = back }
                    } else {
                        st.growthFailureStreak += 1
                        st.growthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: st.growthFailureStreak, baseTicks: baseTicks)
                    }
                    enforce = true
                    logMsg = String(
                        format: "[h2] 连接自适应：TCP %d→%d 无提升，回退到 %d（吞吐 %.1f MB/s）",
                        back, cur, back, trialBps / 1_048_576.0
                    )
                }
            } else {
                guard bps > 0 else { return }
                updateH2BaselineLocked(st, bps: bps)
                guard !st.streamTrialActive, cur < maxConn else { return }

                let globalRate = GlobalRateLimiter.shared.rate
                if globalRate > 0 && bps >= Double(globalRate) { return }

                let perConn = max(1, st.limitPerConn)
                let capacity = Int64(cur) * Int64(perConn)
                if Int64(h2Target) > capacity {
                    let need = AdaptiveTuning.tcpTargetForStreams(streams: h2Target, perConnLimit: perConn, maxConnections: maxConn)
                    var next = AdaptiveTuning.doubleUp(current: cur, max: maxConn)
                    if need > cur && need < next { next = need }
                    guard next > cur else { return }
                    st.desiredConnections = next
                    enforce = true
                    logMsg = "[h2] 连接自适应：容量需要 TCP \(cur)→\(next)（流 \(h2Target)，每连接上限 \(perConn)）"
                } else {
                    guard now >= st.growthCooldownUntilTicks else { return }
                    let belowPeak = st.peakBps > 0 && bps < st.peakBps
                    let perConnSaturated = h2Target > cur && st.limitPerConn >= targetStreamsPerPoolLocked(st)
                    let std = sqrt(max(0, st.baselineVariance))
                    let maxTcp = (st.tcpScaleCeiling > 0 && st.tcpScaleCeiling < maxConn) ? st.tcpScaleCeiling : maxConn
                    let atPeak = st.baselineSamples >= 2 && st.peakBps > 0 && bps >= st.peakBps - std
                    let bwProbe = !belowPeak && !perConnSaturated && atPeak && h2Target > cur && cur < maxTcp && now >= st.tcpScaleCooldownUntilTicks
                    guard belowPeak || perConnSaturated || bwProbe else { return }

                    let next = bwProbe
                        ? min(maxTcp, cur + max(1, cur / 2))
                        : AdaptiveTuning.doubleUp(current: cur, max: maxConn)
                    guard next > cur else { return }
                    st.trialActive = true
                    st.trialForBandwidth = bwProbe
                    st.trialFromConnections = cur
                    st.trialBytes = 0
                    st.trialSamples = 0
                    st.trialStartBps = bps
                    st.trialStartTicks = now
                    st.desiredConnections = next
                    logMsg = String(
                        format: "[h2] 连接自适应：试探 TCP%@ %d→%d（流 %d，当前 %.1f MB/s）",
                        bwProbe ? "（每连接带宽）" : "", cur, next, h2Target, bps / 1_048_576.0
                    )
                }
            }
        }

        if let logMsg { Self.writeLog(logMsg) }
        if enforce { enforceTarget(taskId: taskId) }
    }

    private func tuneH1Connections(taskId: String) {
        let st = stateOf(taskId)
        var logMsg: String?
        var enforce = false

        st.sync.withLock {
            guard st.h1PoolCount > 0 else { return }
            if st.throttleActive || st.suppressRetire > 0 {
                if st.h1TrialActive {
                    st.h1DesiredConnections = st.h1TrialFromConnections
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                    st.h1TrialFailures = 0
                    enforce = true
                }
                return
            }

            let now = AdaptiveTuning.nowTicks()
            if st.h1LastTuneTicks == 0 {
                st.h1LastTuneTicks = now
                return
            }
            let elapsed = now - st.h1LastTuneTicks
            guard elapsed >= AdaptiveTuning.ticksPerSecond else { return }
            let bytes = st.h1WireBytes
            st.h1WireBytes = 0
            st.h1LastTuneTicks = now

            let bps = Double(bytes) * Double(AdaptiveTuning.ticksPerSecond) / Double(max(1, elapsed))
            let target = h1TargetStreamsLocked(st)
            let active = max(0, st.h1ActiveStreams)

            if st.h1TrialActive {
                st.h1TrialBytes += bytes
                st.h1TrialSamples += 1
                guard st.h1TrialSamples >= 3 else { return }
                let trialElapsed = max(1, now - st.h1TrialStartTicks)
                let trialBps = Double(st.h1TrialBytes) * Double(AdaptiveTuning.ticksPerSecond) / Double(trialElapsed)
                let std = sqrt(max(0, st.h1BaselineVariance))
                let curTrial = h1DesiredConnectionsLocked(st)
                let trialThreshold = AdaptiveTuning.h1FailurePressureThreshold(desiredConnections: curTrial)
                let improved = AdaptiveTuning.improved(trialMean: trialBps, baselineMean: st.h1BaselineBps, baselineStdDev: std)
                    && st.h1TrialFailures < trialThreshold

                if improved {
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                    st.h1TrialFailures = 0
                    st.h1GrowthFailureStreak = 0
                    st.h1GrowthCooldownUntilTicks = 0
                    st.h1IdleSinceTicks = 0
                    st.h1ShrinkCooldownUntilTicks = 0
                    updateH1BaselineLocked(st, bps: trialBps)
                    logMsg = String(
                        format: "[h1] 连接自适应：TCP %d→%d 有效（吞吐 %.1f→%.1f MB/s）",
                        st.h1TrialFromConnections, curTrial, st.h1TrialStartBps / 1_048_576.0, trialBps / 1_048_576.0
                    )
                } else {
                    let back = st.h1TrialFromConnections
                    st.h1TrialActive = false
                    st.h1TrialBytes = 0
                    st.h1TrialSamples = 0
                    st.h1TrialFailures = 0
                    st.h1DesiredConnections = back
                    st.h1GrowthFailureStreak += 1
                    let baseTicks = max(AdaptiveTuning.ticksPerSecond, trialElapsed)
                    st.h1GrowthCooldownUntilTicks = now + AdaptiveTuning.backoffTicks(failures: st.h1GrowthFailureStreak, baseTicks: baseTicks)
                    st.h1IdleSinceTicks = 0
                    enforce = true
                    logMsg = String(
                        format: "[h1] 连接自适应：TCP %d→%d 无提升，回退到 %d（吞吐 %.1f MB/s）",
                        back, curTrial, back, trialBps / 1_048_576.0
                    )
                }
            } else {
                var cur = h1DesiredConnectionsLocked(st)
                if st.h1BaselineSamples >= 2 && AdaptiveTuning.h1ShouldShrinkIdle(activeStreams: active, currentConnections: cur) {
                    let window = AdaptiveTuning.h1ObservationWindowTicks(baselineSamples: st.h1BaselineSamples)
                    if st.h1IdleSinceTicks == 0 {
                        st.h1IdleSinceTicks = now
                    } else if now - st.h1IdleSinceTicks >= window && now >= st.h1ShrinkCooldownUntilTicks {
                        let next = AdaptiveTuning.h1IdleShrinkTarget(activeStreams: active, currentConnections: cur, minConnections: st.h1PoolCount)
                        if next < cur {
                            st.h1DesiredConnections = next
                            st.h1IdleSinceTicks = 0
                            st.h1ShrinkCooldownUntilTicks = now + window
                            st.h1FailureCount = 0
                            st.h1FailureWindowStartTicks = now
                            enforce = true
                            logMsg = "[h1] 连接收缩：活跃 \(active) / 目标 \(cur)→\(next)"
                        }
                    }
                } else {
                    st.h1IdleSinceTicks = 0
                }

                if bps > 0 {
                    updateH1BaselineLocked(st, bps: bps)
                    cur = h1DesiredConnectionsLocked(st)
                    if active >= cur && cur < target && now >= st.h1GrowthCooldownUntilTicks {
                        let next = AdaptiveTuning.doubleUp(current: cur, max: target)
                        if next > cur {
                            st.h1TrialActive = true
                            st.h1TrialFromConnections = cur
                            st.h1TrialBytes = 0
                            st.h1TrialSamples = 0
                            st.h1TrialFailures = 0
                            st.h1FailureCount = 0
                            st.h1FailureWindowStartTicks = now
                            st.h1IdleSinceTicks = 0
                            st.h1TrialStartBps = bps
                            st.h1TrialStartTicks = now
                            st.h1DesiredConnections = next
                            logMsg = String(
                                format: "[h1] 连接自适应：试探 TCP %d→%d（流 %d，当前 %.1f MB/s）",
                                cur, next, target, bps / 1_048_576.0
                            )
                        }
                    }
                }
            }
        }

        if let logMsg { Self.writeLog(logMsg) }
        if enforce { enforceTarget(taskId: taskId) }
    }

    private func watchConnectionThroughput() {
        var logs: [String] = []
        gate.withLock {
            for pool in pools.values where pool.protocolState.currentProtocol == .h2 {
                let st = stateOfLocked(pool.taskId)
                let (healthy, limit, suppressed): (Bool, Int, Bool) = st.sync.withLock {
                    let std = sqrt(max(0, st.baselineVariance))
                    let ok = st.baselineSamples >= 2 && st.baselineBps > 0 && st.lastBps >= st.baselineBps - std
                    let s = Int(min(Int64(Int.max), st.baselineSamples))
                    return (ok, AdaptiveTuning.zeroThroughputRetireSamples(baselineSamples: s), st.suppressRetire > 0)
                }

                for c in pool.conns {
                    let logOpt: String? = c.sync.withLock {
                        let got = c.bytesIn
                        c.bytesIn = 0
                        if c.retired || c.draining || c.inFlight <= 0 || suppressed {
                            c.lowSec = 0
                            return nil
                        }
                        if got <= 0 && healthy {
                            c.lowSec += 1
                            if c.lowSec >= limit {
                                c.retired = true
                                c.lowSec = 0
                                return "[h2] 连接连续零吞吐且本任务总吞吐正常（\(c.inFlight) 路在途），退役重建"
                            }
                        } else {
                            c.lowSec = 0
                        }
                        return nil
                    }
                    if let l = logOpt { logs.append(l) }
                }
            }
        }
        for l in logs { Self.writeLog(l) }
    }

    private func maybeReportPool(pool: PoolState, taskId: String, force: Bool = false) {
        let proto = pool.protocolState.currentProtocol
        // Strictly skip [?] summary when protocol is still unknown
        guard proto != .unknown else { return }

        let st = stateOf(taskId)
        let now = AdaptiveTuning.nowTicks()
        let shouldReport: Bool = st.sync.withLock {
            if !force && st.lastPoolReportTicks != 0 && now - st.lastPoolReportTicks < 20 * AdaptiveTuning.ticksPerSecond {
                return false
            }
            st.lastPoolReportTicks = now
            return true
        }
        guard shouldReport else { return }

        let snapshot: [Conn] = gate.withLock { pool.conns }
        var active = 0
        var idle = 0
        var retired = 0
        var draining = 0
        let sampleLimit = max(4, Int(sqrt(Double(max(1, snapshot.count)))))
        var sample: [String] = []
        sample.reserveCapacity(min(sampleLimit, snapshot.count))

        for c in snapshot {
            let (isRet, isDrain, inflight) = c.sync.withLock { (c.retired, c.draining, c.inFlight) }
            if isRet { retired += 1; continue }
            if isDrain { draining += 1; continue }
            if inflight > 0 { active += 1 } else { idle += 1 }
            if sample.count < sampleLimit { sample.append("\(inflight)") }
        }

        let (desired, targetStreams, limitPerConn): (Int, Int, Int) = st.sync.withLock {
            (
                desiredConnectionsForPoolLocked(st, protocol: proto),
                targetStreamsPerPoolLocked(st),
                proto == .h1 ? 1 : st.limitPerConn
            )
        }

        let tag = proto == .h1 ? "[h1] " : "[h2] "
        let taskPrefix = taskId.isEmpty ? "" : "[\(taskId.prefix(8))] "
        let sampleStr = sample.isEmpty ? "" : " 样本=\(sample.joined(separator: "/"))"
        Self.writeLog(
            "\(tag)\(taskPrefix)\(pool.host) 连接数=\(snapshot.count) 目标连接=\(desired) 目标流=\(targetStreams) 活跃=\(active) 空闲=\(idle) 退役=\(retired) 收缩=\(draining) 上限=\(limitPerConn)\(sampleStr)"
        )
    }
}
