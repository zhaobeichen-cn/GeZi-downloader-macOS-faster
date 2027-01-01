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

/// Pure mathematical rules for adaptive stream/TCP concurrency control (port of upstream `AdaptiveTuning.cs`).
///
/// Only protocol/physical boundaries and user caps are fixed; speed baselines, trials, backoff,
/// and throttle ratios are all derived from observed distributions.
public enum AdaptiveTuning {
    /// 100-nanosecond ticks per second (matching .NET `TimeSpan.TicksPerSecond` for exact formula parity).
    public static let ticksPerSecond: Int64 = 10_000_000
    public static let ticksPerMillisecond: Int64 = 10_000

    public static func nowTicks() -> Int64 {
        Int64(Date().timeIntervalSinceReferenceDate * Double(ticksPerSecond))
    }

    public static func clamp(_ value: Int, min minVal: Int, max maxVal: Int) -> Int {
        let hi = maxVal < minVal ? minVal : maxVal
        if value < minVal { return minVal }
        if value > hi { return hi }
        return value
    }

    /// Initial stream target: multiplexed transports start at user cap (throttled per-conn by transport);
    /// single-stream transports start from 1.
    public static func initialStreamTarget(multiplexed: Bool, maxStreams: Int) -> Int {
        guard maxStreams >= 1 else { return 1 }
        return multiplexed ? maxStreams : 1
    }

    /// Speculative doubling bounded by `max`.
    public static func doubleUp(current: Int, max maxVal: Int) -> Int {
        let cap = maxVal < 1 ? 1 : maxVal
        let cur = current < 1 ? 1 : current
        if cur >= cap { return cap }
        let next = Int64(cur) * 2
        return Int(min(Int64(cap), next))
    }

    /// Binary halving on throttle or failure pressure, keeping at least 1.
    public static func halveDown(current: Int) -> Int {
        guard current > 1 else { return 1 }
        return max(1, current / 2)
    }

    /// Exponential backoff derived from observed window `baseTicks` (`shift` clamped to `0...10`).
    public static func backoffTicks(failures: Int, baseTicks: Int64) -> Int64 {
        let base = baseTicks < 1 ? 1 : baseTicks
        let shift = failures < 0 ? 0 : (failures > 10 ? 10 : failures)
        let mult = Int64(1) << shift
        if base > Int64.max / mult { return Int64.max }
        return base * mult
    }

    /// Returns true if `trialMean` significantly beats baseline (`> baselineMean + baselineStdDev`).
    public static func improved(trialMean: Double, baselineMean: Double, baselineStdDev: Double) -> Bool {
        if trialMean <= 0 { return false }
        if baselineMean <= 0 { return true }
        let noise = baselineStdDev > 0 ? baselineStdDev : 0
        return trialMean > baselineMean + noise
    }

    /// Derives TCP connection target from stream target and observed per-connection stream limit.
    public static func tcpTargetForStreams(streams: Int, perConnLimit: Int, maxConnections: Int) -> Int {
        let s = max(1, streams)
        let per = max(1, perConnLimit)
        let cap = max(1, maxConnections)
        let need = (Int64(s) + Int64(per) - 1) / Int64(per)
        return Int(min(Int64(cap), max(1, need)))
    }

    /// Proportionally scales TCP target down during throttle, keeping at least 1.
    public static func scaledTcpTarget(preTcp: Int, preStreams: Int, newStreams: Int, maxConnections: Int) -> Int {
        let cap = max(1, maxConnections)
        let tcp = max(1, preTcp)
        let oldS = max(1, preStreams)
        let newS = max(1, newStreams)
        let scaled = (Int64(tcp) * Int64(newS) + Int64(oldS) - 1) / Int64(oldS)
        return Int(min(Int64(cap), min(Int64(tcp), max(1, scaled))))
    }

    /// Initial TCP count derived from `2 * floor(sqrt(maxConnections))`, lifted if needed for `streams`.
    public static func initialTcpCount(maxConnections: Int, streams: Int = 0) -> Int {
        let cap = max(1, maxConnections)
        let root = max(1, Int(sqrt(Double(cap))))
        var initial = root * 2
        if streams > 0 {
            let targetPerConn = cap
            let need = (streams + targetPerConn - 1) / targetPerConn
            if need > initial { initial = need }
            if initial > streams { initial = streams }
        }
        return clamp(initial, min: 1, max: cap)
    }

    /// Initial per-connection stream limit distributed across `initialTcpCount`.
    public static func initialPerConnLimit(streams: Int, maxConnections: Int) -> Int {
        let s = max(1, streams)
        let cap = max(1, maxConnections)
        let initialTcp = min(s, initialTcpCount(maxConnections: cap, streams: s))
        return (s + initialTcp - 1) / max(1, initialTcp)
    }

    /// Doubles per-connection stream limit up to `maxStreams`.
    public static func nextPerConnLimit(current: Int, maxStreams: Int) -> Int {
        let cap = max(1, maxStreams)
        let cur = max(1, current)
        if cur >= cap { return cap }
        let next = Int64(cur) * 2
        return Int(min(Int64(cap), next))
    }

    /// H1 uses 1 stream per TCP connection: total TCP target equals `streamsPerPool * pools`.
    public static func h1TargetConnections(streamsPerPool: Int, pools: Int) -> Int {
        let per = max(1, streamsPerPool)
        let p = max(1, pools)
        let total = Int64(per) * Int64(p)
        return Int(min(Int64(Int.max), total))
    }

    /// Initial H1 TCP count per pool using `initialTcpCount`, scaled across pools.
    public static func h1InitialTcpCount(streamsPerPool: Int, pools: Int) -> Int {
        let per = max(1, streamsPerPool)
        let p = max(1, pools)
        let perPool = initialTcpCount(maxConnections: per, streams: per)
        var total = Int64(perPool) * Int64(p)
        let target = Int64(h1TargetConnections(streamsPerPool: per, pools: p))
        if total > target { total = target }
        if total < Int64(p) { total = Int64(p) }
        return Int(total)
    }

    /// H1 failure pressure threshold: `max(2, ceil(sqrt(desiredConnections)))`.
    public static func h1FailurePressureThreshold(desiredConnections: Int) -> Int {
        let d = max(1, desiredConnections)
        let n = Int(ceil(sqrt(Double(d))))
        return max(2, n)
    }

    /// H1 idle shrink / failure observation window in 100ns ticks: `max(2, ceil(log2(baselineSamples)))` seconds.
    public static func h1ObservationWindowTicks(baselineSamples: Int64) -> Int64 {
        let s = max(Int64(2), baselineSamples)
        let seconds = max(2, Int(ceil(log2(Double(s)))))
        return Int64(seconds) * ticksPerSecond
    }

    /// Returns true when active H1 streams fall below half of current TCP connections (hysteresis).
    public static func h1ShouldShrinkIdle(activeStreams: Int, currentConnections: Int) -> Bool {
        guard currentConnections >= 2 else { return false }
        let active = max(0, activeStreams)
        return Int64(active) * 2 < Int64(currentConnections)
    }

    /// Target H1 TCP count on idle shrink: keeps 1.5x active streams and halves at most once per step.
    public static func h1IdleShrinkTarget(activeStreams: Int, currentConnections: Int, minConnections: Int) -> Int {
        let cur = max(1, currentConnections)
        let floor = max(1, minConnections)
        let active = max(0, activeStreams)
        let keep = active + active / 2
        let half = cur / 2
        var next = max(keep, half)
        if next < floor { next = floor }
        if next > cur { next = cur }
        return next
    }

    /// Consecutive zero-throughput samples required before retiring an H2 connection.
    public static func zeroThroughputRetireSamples(baselineSamples: Int) -> Int {
        let s = max(2, baselineSamples)
        let n = Int(ceil(sqrt(Double(s))))
        return max(2, n)
    }

    /// Failure threshold before retiring a connection (`ceil(log2(max(2, streamsPerConnection)))`).
    public static func retireFailureThreshold(streamsPerConnection: Int) -> Int {
        let spc = max(1, streamsPerConnection)
        let n = Int(ceil(log2(Double(max(2, spc)))))
        return max(1, n)
    }

    /// Systemic throttle predicate: majority of sampled workers are slow and total throughput falls below `mean - stddev`.
    public static func isSystemicSlow(
        totalBps: Double,
        baselineMean: Double,
        baselineStdDev: Double,
        sampled: Int,
        slowCount: Int
    ) -> Bool {
        guard sampled >= 2, baselineMean > 0 else { return false }
        guard slowCount * 2 >= sampled else { return false }
        if totalBps <= 0 { return true }
        let noise = baselineStdDev > 0 ? baselineStdDev : 0
        return totalBps < baselineMean - noise
    }
}

/// Systemic server-side throttle detector using Welford online mean/variance and 2-round hysteresis.
public final class AdaptiveThrottleDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var mean: Double = 0
    private var variance: Double = 0
    private var sampleCount: Int64 = 0
    private var holdUntilMs: Int64 = 0
    private var _logged: Bool = false
    private var slowStreak: Int = 0
    private var recoverStreak: Int = 0
    private var _active: Bool = false

    public init() {}

    public var active: Bool { lock.withLock { _active } }
    public var logged: Bool { lock.withLock { _logged } }
    public var baselineMean: Double { lock.withLock { mean } }
    public var baselineStdDev: Double { lock.withLock { sqrt(max(0, variance)) } }
    public var samples: Int64 { lock.withLock { sampleCount } }

    /// Evaluates one monitoring round.
    /// Returns `(throttled, newlyLogged)`. When `sampled < 2` and `active > 0`, returns `(true, false)`
    /// to suppress premature preemption during startup without flipping persistent `active` state.
    public func evaluate(
        totalBps: Double,
        sampled: Int,
        slowCount: Int,
        active: Int,
        nowMs: Int64,
        holdMs: Int
    ) -> (throttled: Bool, newlyLogged: Bool) {
        lock.lock()
        defer { lock.unlock() }

        var newlyLogged = false
        if active <= 0 {
            _active = false
            slowStreak = 0
            recoverStreak = 0
            _logged = false
            return (false, false)
        }

        if sampled < 2 {
            return (true, false)
        }

        let stdDev = sqrt(max(0, variance))
        let baselineReady = sampleCount >= 2 && mean > 0
        let systemic = baselineReady && AdaptiveTuning.isSystemicSlow(
            totalBps: totalBps,
            baselineMean: mean,
            baselineStdDev: stdDev,
            sampled: sampled,
            slowCount: slowCount
        )

        if systemic {
            slowStreak += 1
            recoverStreak = 0
            if slowStreak >= 2 {
                let hold = max(1000, holdMs)
                holdUntilMs = nowMs + Int64(hold)
                if !_logged {
                    _logged = true
                    newlyLogged = true
                }
                _active = true
            }
        } else {
            slowStreak = 0
            if _active {
                let recovered = totalBps > 0 && mean > 0 && totalBps >= mean
                if recovered {
                    recoverStreak += 1
                } else {
                    recoverStreak = 0
                }
                if recoverStreak >= 2 {
                    _active = false
                    recoverStreak = 0
                }
            }
        }

        if !_active && !systemic && totalBps > 0 {
            updateBaselineLocked(totalBps)
        }
        return (_active, newlyLogged)
    }

    @discardableResult
    public func clearLogged() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _logged else { return false }
        _logged = false
        return true
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        mean = 0
        variance = 0
        sampleCount = 0
        holdUntilMs = 0
        _logged = false
        slowStreak = 0
        recoverStreak = 0
        _active = false
    }

    private func updateBaselineLocked(_ value: Double) {
        sampleCount += 1
        let delta = value - mean
        mean += delta / Double(sampleCount)
        if sampleCount > 1 {
            let delta2 = value - mean
            variance = ((variance * Double(sampleCount - 1)) + delta * delta2) / Double(sampleCount)
            if variance < 0 { variance = 0 }
        } else {
            variance = 0
        }
    }
}

/// Per-task rolling-window governor limiting slow-connection reconnects (max 4 per 10 seconds per task).
public final class SpeedReconnectGovernor: @unchecked Sendable {
    public static let shared = SpeedReconnectGovernor()
    public static let windowMs: Int64 = 10_000
    public static let maxPerWindow: Int = 4

    private struct WindowState {
        var startMs: Int64 = 0
        var count: Int = 0
    }

    private let lock = NSLock()
    private var windows: [String: WindowState] = [:]

    public init() {}

    public func tryAcquire(taskId: String = "") -> Bool {
        let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
        lock.lock()
        defer { lock.unlock() }
        var state = windows[taskId] ?? WindowState()
        let elapsed = state.startMs == 0 ? Int64.max : (nowMs - state.startMs)
        if elapsed >= Self.windowMs {
            state.startMs = nowMs
            state.count = 0
        }
        state.count += 1
        windows[taskId] = state
        return state.count <= Self.maxPerWindow
    }

    public func forget(taskId: String) {
        lock.lock()
        windows.removeValue(forKey: taskId)
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        windows.removeAll()
        lock.unlock()
    }
}
