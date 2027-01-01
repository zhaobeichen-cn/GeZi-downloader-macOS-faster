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

/// Per-cloud-drive connection budgets (v2.5.1: unified 2048 ceiling, per-task independent).
public enum PanConnBudget {
    public static let quark = 2048
    public static let uc = 2048
    public static let aliyun = 2048
    public static let xunlei = 2048
    public static let panCount = 4
    public static let minBlockingFloor = 16

    public static func normalizePanKind(_ panKind: Int) -> Int {
        (panKind < 0 || panKind >= panCount) ? 0 : panKind
    }

    public static func budgetFor(_ kind: PanKind) -> Int {
        switch kind {
        case .quark: return quark
        case .uc: return uc
        case .aliyun: return aliyun
        case .xunlei: return xunlei
        }
    }

    /// Independent per-task budget (v2.5.1 REDLINE #58: no cross-task budget dilution).
    public static func softCap(panBudget: Int, panRunning: Int) -> Int {
        _ = panRunning
        return max(1, panBudget)
    }

    public static func blockingMinimum(panBudget: Int, panRunning: Int) -> Int {
        _ = panRunning
        return max(1, min(panBudget, minBlockingFloor))
    }
}

/// Physical-disk aggregate concurrency limiter for rotational HDDs (clamps downward only).
public enum DiskConnBudget {
    public static let defaultHddCap = 32

    public static func diskCapFor(isHdd: Bool, hddCap: Int = defaultHddCap) -> Int {
        guard isHdd else { return 0 }
        return max(1, hddCap > 0 ? hddCap : defaultHddCap)
    }

    public static func softCap(diskCap: Int, tasksOnDisk: Int) -> Int {
        guard diskCap > 0 else { return 0 }
        let running = max(1, tasksOnDisk)
        let share = max(1, diskCap / running)
        return min(diskCap, share * 2)
    }

    /// Clamps requested connections downward only; never raises above user-requested cap.
    public static func apply(want: Int, softCap: Int) -> Int {
        guard softCap > 0 else { return max(1, want) }
        return max(1, min(want, softCap))
    }
}

/// Distinguishes automatic concurrency budget from explicit SpeedTier ceiling (fixes Quark 512 -> 256 bug).
public enum ConcurrencyBudget {
    public static let globalCap = 256
    public static let globalFloor = 64
    public static let perTaskCap = 64

    public static func globalFor(autoTasks: Int) -> Int {
        let tasks = max(1, autoTasks)
        return min(globalCap, max(globalFloor, tasks * perTaskCap))
    }

    public static func forExplicit(tierCeiling: Int, plannedTasks: Int) -> Int {
        max(1, tierCeiling) * max(1, plannedTasks)
    }
}

/// Per-cloud-drive HTTP protocol preference (`auto` prefers H2 with H1 fallback).
public enum PanProtocolMode: Int, Codable, CaseIterable, Identifiable, Sendable {
    case auto = 0
    case h1 = 1
    case h2 = 2

    public var id: Int { rawValue }

    public static func normalize(_ raw: Int) -> PanProtocolMode {
        PanProtocolMode(rawValue: raw) ?? .auto
    }

    public var name: String {
        switch self {
        case .auto: return "自动"
        case .h1: return "H1"
        case .h2: return "H2"
        }
    }
}

/// Thread-safe process-wide registry of per-pan protocol preferences.
public enum PanProtocolPolicy {
    private static let lock = NSLock()
    private static var modes: [PanKind: PanProtocolMode] = [:]

    public static func mode(for kind: PanKind) -> PanProtocolMode {
        lock.lock()
        defer { lock.unlock() }
        return modes[kind] ?? .auto
    }

    public static func setMode(_ mode: PanProtocolMode, for kind: PanKind) {
        lock.lock()
        modes[kind] = mode
        lock.unlock()
    }

    public static func applyAll(_ map: [PanKind: PanProtocolMode]) {
        lock.lock()
        modes = map
        lock.unlock()
    }
}

/// Three-level speed tier ceiling slider (Standard 512 / Output 1024 / Overdrive 2048).
public enum SpeedTier: Int, Codable, CaseIterable, Identifiable, Sendable {
    case standard = 0
    case boost = 1
    case overload = 2

    public var id: Int { rawValue }

    public static let standardCeiling = 512
    public static let boostCeiling = 1024
    public static let overloadCeiling = 2048

    public static func normalize(_ raw: Int) -> SpeedTier {
        if raw <= 0 { return .standard }
        if raw >= 2 { return .overload }
        return .boost
    }

    public var ceiling: Int {
        switch self {
        case .standard: return Self.standardCeiling
        case .boost: return Self.boostCeiling
        case .overload: return Self.overloadCeiling
        }
    }

    public var name: String {
        switch self {
        case .standard: return "标准"
        case .boost: return "输出"
        case .overload: return "超载"
        }
    }

    public var hint: String {
        switch self {
        case .standard:
            return "标准：单文件最多 512 条连接。最稳，也最不容易触发网盘限流。"
        case .boost:
            return "输出：单文件最多 1024 条连接。连接多、并发高，适合大文件赶时间。"
        case .overload:
            return "超载：单文件最多 2048 条连接。极限压榨带宽，对路由器和网盘风控压力最大。"
        }
    }

    public func clamp(_ threads: Int) -> Int {
        guard threads > 0 else { return threads }
        return min(threads, ceiling)
    }

    public func visiblePresets(from allPresets: [Int]) -> [Int] {
        guard !allPresets.isEmpty else { return [] }
        let filtered = allPresets.filter { $0 <= ceiling }
        if !filtered.isEmpty { return filtered }
        return [allPresets.min() ?? 16]
    }
}

/// Pure calculation rules for chunk sizing, memory backpressure, and hash trust.
public enum DownloadSizing {
    public static let targetSeconds: Double = 5.0
    public static let maxSliceBytes: Int64 = 4 * 1024 * 1024
    public static let defaultInflightCap = 512
    public static let hddBatchMaxCount = 512
    public static let hddBatchMaxBytes: Int64 = 64 * 1024 * 1024
    public static let totalMemoryBudgetBytes: Int64 = 128 * 1024 * 1024
    public static let autoPerTaskCapBytes: Int64 = 64 * 1024 * 1024
    public static let minPerTaskBufferBytes: Int64 = 16 * 1024 * 1024

    private static let budgetLock = NSLock()
    private static var _configuredMemoryBudgetBytes: Int64 = 0
    private static var _activeTasks: Int = 0
    private static var _plannedTasks: Int = 1

    public static var configuredMemoryBudgetBytes: Int64 {
        get { budgetLock.withLock { _configuredMemoryBudgetBytes } }
        set { budgetLock.withLock { _configuredMemoryBudgetBytes = max(0, newValue) } }
    }

    public static var activeTasks: Int {
        get { budgetLock.withLock { _activeTasks } }
        set { budgetLock.withLock { _activeTasks = max(0, newValue) } }
    }

    public static var plannedTasks: Int {
        get { budgetLock.withLock { _plannedTasks } }
        set { budgetLock.withLock { _plannedTasks = max(1, newValue) } }
    }

    /// Quark's API md5 metadata does not match actual file bytes; UC/Aliyun/Xunlei are trusted.
    public static func trustsExpectedHash(panKind: PanKind) -> Bool {
        panKind != .quark
    }

    /// Dynamic per-task write-coalescing memory buffer cap respecting active tasks and user budget.
    public static func memoryBufferBytes(isHdd: Bool) -> Int64 {
        _ = isHdd
        let (configured, active, planned) = budgetLock.withLock {
            (_configuredMemoryBudgetBytes, _activeTasks, _plannedTasks)
        }
        let tasks = max(1, active > 0 ? active : planned)
        let total = configured > 0 ? configured : totalMemoryBudgetBytes
        var perTask = total / Int64(tasks)
        if configured == 0 {
            perTask = min(perTask, autoPerTaskCapBytes)
        }
        return max(minPerTaskBufferBytes, perTask)
    }

    public static func requiredDiskBytes(fileBytes: Int64, alreadyAllocated: Int64 = 0) -> Int64 {
        guard fileBytes > 0 else { return 0 }
        return max(0, fileBytes - max(0, alreadyAllocated))
    }

    public static func plannedConcurrency(jobCount: Int, maxConcurrent: Int) -> Int {
        if jobCount == 1 { return 1 }
        return max(1, min(jobCount, maxConcurrent))
    }

    public static func panBucketBudget(totalBudget: Int, bucketCount: Int, totalCount: Int, minPerFile: Int) -> Int {
        let floor = max(1, minPerFile)
        guard totalBudget > 0, totalCount > 0, bucketCount > 0 else { return floor }
        let bc = min(bucketCount, totalCount)
        let b = Int((Int64(totalBudget) * Int64(bc)) / Int64(totalCount))
        return min(totalBudget, max(floor, b))
    }

    public static func adaptiveSliceBytes(avgPerConnBps: Double, minBytes: Int64) -> Int64 {
        guard avgPerConnBps > 0, minBytes > 0 else { return 0 }
        let want = avgPerConnBps * targetSeconds
        let clamped = min(Double(maxSliceBytes), max(Double(minBytes), want))
        return Int64(clamped)
    }

    public static func tailShrink(remaining: Int64, workers: Int, baseSlice: Int64, minBytes: Int64) -> Int64 {
        guard remaining > 0, baseSlice > 0, minBytes > 0 else { return 0 }
        let w = max(1, workers)
        let (limit, overflow) = Int64(w).multipliedReportingOverflow(by: baseSlice)
        if !overflow && remaining <= limit {
            let divided = remaining / Int64(w)
            return min(baseSlice, max(minBytes, divided))
        }
        return baseSlice
    }
}

/// Pure peer-median slow connection watchdog calculations.
public enum SlowWatchdog {
    public static let deathFloorBps: Int64 = 4 * 1024
    public static let minMedianSamples = 2
    public static let reconnectCostMs: Int64 = 1000
    public static let endgameReconnectCostMs: Int64 = 5000

    public static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.map { max(0.0, $0) }.sorted()
        let n = sorted.count
        if (n & 1) == 1 {
            return sorted[n / 2]
        }
        return (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0
    }

    public static func dynamicFloorFromMedian(medianBps: Double, ratio: Double = 0.5) -> Int64 {
        guard medianBps > 0, ratio > 0 else { return 0 }
        return Int64(medianBps * ratio)
    }

    public static func effectiveFloor(dynamicFloor: Int64, absoluteFloor: Int64, deathFloor: Int64 = deathFloorBps) -> Int64 {
        let death = deathFloor > 0 ? deathFloor : deathFloorBps
        let chosen = dynamicFloor > 0 ? dynamicFloor : absoluteFloor
        return max(death, chosen)
    }

    public static func shouldReconnect(bps: Double, remainingBytes: Int64, costMs: Int64 = reconnectCostMs) -> Bool {
        guard remainingBytes > 0 else { return false }
        let cost = costMs > 0 ? costMs : reconnectCostMs
        if bps <= 0 { return true }
        let remainMs = Double(remainingBytes) * 1000.0 / bps
        return remainMs > Double(cost)
    }
}

/// Passive Risk Advisor sample observed from completed/stalled downloads.
public struct AdvisorSample: Codable, Equatable, Sendable {
    public var panKind: PanKind
    public var threads: Int
    public var peakBps: Int64
    public var stalled: Bool
    public var completed: Bool
    public var timestamp: Date

    public init(
        panKind: PanKind,
        threads: Int,
        peakBps: Int64,
        stalled: Bool,
        completed: Bool,
        timestamp: Date = Date()
    ) {
        self.panKind = panKind
        self.threads = threads
        self.peakBps = peakBps
        self.stalled = stalled
        self.completed = completed
        self.timestamp = timestamp
    }
}

public struct AdvisorVerdict: Equatable, Sendable {
    public var ready: Bool = false
    public var sampleCount: Int = 0
    public var redLine: Int = 0
    public var suggestMin: Int = 0
    public var suggestMax: Int = 0
    public var bestPeakBps: Int64 = 0

    public init(
        ready: Bool = false,
        sampleCount: Int = 0,
        redLine: Int = 0,
        suggestMin: Int = 0,
        suggestMax: Int = 0,
        bestPeakBps: Int64 = 0
    ) {
        self.ready = ready
        self.sampleCount = sampleCount
        self.redLine = redLine
        self.suggestMin = suggestMin
        self.suggestMax = suggestMax
        self.bestPeakBps = bestPeakBps
    }
}

/// Passive Risk Advisor engine: decay by age, prioritize failure memory (redline), cold-start guard.
public enum AdvisorEngine {
    public static let minSamples = 3
    public static let freshDays = 7
    public static let maxDays = 30
    public static let floorThreads = 16

    private struct Merged {
        var peakBps: Int64 = 0
        var stalled: Bool = false
        var completed: Bool = false
        var fresh: Int = 0
    }

    public static func adviseFor(samples: [AdvisorSample], panKind: PanKind, now: Date = Date()) -> AdvisorVerdict {
        let maxAge = TimeInterval(maxDays) * 86400
        let filtered = samples.filter { s in
            guard s.panKind == panKind else { return false }
            let age = max(0, now.timeIntervalSince(s.timestamp))
            return age <= maxAge
        }
        return advise(samples: filtered, now: now)
    }

    public static func advise(samples: [AdvisorSample], now: Date = Date()) -> AdvisorVerdict {
        var v = AdvisorVerdict()
        v.sampleCount = samples.count
        v.ready = samples.count >= minSamples
        guard v.ready else { return v }

        let freshWindow = TimeInterval(freshDays) * 86400
        var byThreads: [Int: Merged] = [:]
        for s in samples where s.threads >= 1 {
            var m = byThreads[s.threads] ?? Merged()
            if s.peakBps > m.peakBps { m.peakBps = s.peakBps }
            if s.stalled { m.stalled = true }
            if s.completed { m.completed = true }
            if now.timeIntervalSince(s.timestamp) <= freshWindow { m.fresh += 1 }
            byThreads[s.threads] = m
        }

        // Redline = smallest thread count where stall occurred
        var redLine = 0
        for (t, m) in byThreads where m.stalled {
            if redLine == 0 || t < redLine { redLine = t }
        }
        v.redLine = redLine

        // Pick highest peak speed among non-stalled completed tiers
        var suggest = 0
        var suggestBps: Int64 = -1
        var suggestFresh = -1
        for (t, m) in byThreads where !m.stalled && m.completed {
            if m.peakBps > suggestBps || (m.peakBps == suggestBps && m.fresh > suggestFresh) {
                suggestBps = m.peakBps
                suggest = t
                suggestFresh = m.fresh
            }
        }

        if suggest > 0 {
            if redLine > 0 && suggest >= redLine {
                let under = byThreads
                    .filter { !$0.value.stalled && $0.value.completed && $0.key < redLine }
                    .max { $0.key < $1.key }
                if let under {
                    suggest = under.key
                    suggestBps = under.value.peakBps
                } else {
                    suggest = max(floorThreads, redLine / 2)
                    suggestBps = -1
                }
            }
        } else if redLine > 0 {
            suggest = max(floorThreads, redLine / 2)
        }

        v.suggestMax = suggest
        v.suggestMin = suggest > 0 ? max(floorThreads, suggest / 2) : 0
        v.bestPeakBps = max(0, suggestBps)
        return v
    }
}

/// Exact byte-accounting reconciliation when carving a tail slice from an active chunk.
/// Prevents "100% progress while still downloading" if a worker wrote past `newEnd` during split.
public enum ChunkSplitAccounting {
    public static func reconcile(start: Int64, position: Int64, newEnd: Int64) -> (newPosition: Int64, carriedBytes: Int64) {
        let newLen = newEnd >= start ? (newEnd - start + 1) : 0
        let pos = max(0, position)
        if pos <= newLen {
            return (pos, 0)
        }
        return (newLen, pos - newLen)
    }
}

/// Tolerates transient HTTP 200 responses before declaring a server Range-incapable.
public final class RangeDowngradeGate: @unchecked Sendable {
    public static let defaultTolerance = 3
    public static let defaultWindowMs: Int64 = 60_000

    private let lock = NSLock()
    private var timestampsMs: [Int64] = []

    public init() {}

    /// Records a non-Range (HTTP 200) observation and returns true once observations reach `tolerance` within `windowMs`.
    public func observe(
        nowMs: Int64,
        tolerance: Int = defaultTolerance,
        windowMs: Int64 = defaultWindowMs
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let cutoff = nowMs - max(1000, windowMs)
        timestampsMs.removeAll { $0 < cutoff }
        timestampsMs.append(nowMs)
        return timestampsMs.count >= max(1, tolerance)
    }

    public func reset() {
        lock.lock()
        timestampsMs.removeAll()
        lock.unlock()
    }
}

/// Classification rules for streaming playback probe ranges vs sequential media reads.
public enum PlaybackRange {
    public static let probeMaxBytes: Int64 = 1 * 1024 * 1024
    public static let tailWindowBytes: Int64 = 16 * 1024 * 1024
    public static let rescueMaxBytes: Int64 = 4 * 1024 * 1024

    public static func isProbe(start: Int64, end: Int64, total: Int64, suffix: Bool = false) -> Bool {
        guard total > 0 else { return false }
        if suffix { return true }
        let len = end >= start ? (end - start + 1) : 0
        if len <= 0 || len > probeMaxBytes { return false }
        if start == 0 { return true }
        if start >= max(0, total - tailWindowBytes) { return true }
        return false
    }
}
