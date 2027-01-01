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

/// Global token-bucket bandwidth rate limiter shared across all concurrent chunks/tasks.
/// Sleeps at most 50ms per slice with cooperative cancellation checks.
public final class GlobalRateLimiter: @unchecked Sendable {
    public static let shared = GlobalRateLimiter()

    private let lock = NSLock()
    private var _rate: Int64 = 0 // bytes/sec; <= 0 means unlimited
    private var tokens: Double = 0
    private var capacity: Double = 0
    private var lastUptime: TimeInterval

    public init() {
        self.lastUptime = ProcessInfo.processInfo.systemUptime
    }

    /// Sets global rate limit in bytes/sec (`<= 0` disables rate limiting).
    public func setRate(_ bytesPerSecond: Int64) {
        lock.lock()
        defer { lock.unlock() }
        _rate = bytesPerSecond > 0 ? bytesPerSecond : 0
        // 1.5s burst allowance absorbs scheduling jitter without an initial spike
        capacity = Double(_rate) * 1.5
        if tokens > capacity { tokens = capacity }
        lastUptime = ProcessInfo.processInfo.systemUptime
    }

    /// Current global rate limit in bytes/sec (`0` = unlimited).
    public var rate: Int64 {
        lock.withLock { _rate }
    }

    /// Acquires permission to transfer `bytes`. Returns immediately when rate limiting is disabled.
    public func acquire(bytes: Int) async throws {
        guard bytes > 0 else { return }

        while true {
            try Task.checkCancellation()

            let waitMs: Int? = lock.withLock {
                guard _rate > 0 else { return nil }
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = now - lastUptime
                if elapsed > 0 {
                    tokens += elapsed * Double(_rate)
                    if tokens > capacity { tokens = capacity }
                    lastUptime = now
                }

                let needBytes = Double(bytes)
                if tokens >= needBytes {
                    tokens -= needBytes
                    return nil
                }

                let deficit = needBytes - tokens
                let ms = deficit * 1000.0 / Double(_rate)
                return min(50, max(1, Int(ms)))
            }

            guard let delayMs = waitMs else { return }
            try await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }
    }
}

/// 2-second ring-buffer smoothed bandwidth tracker (port of upstream `Bandwidth.cs`).
public final class BandwidthTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastCheckpoint: TimeInterval
    private var bytesSinceCheckpoint: Int64 = 0
    private var sampleCount: Int64 = 0
    private var instantSpeed: Double = 0
    private var averageSpeed: Double = 0
    private var smoothedSpeed: Double = 0
    private var window: [Double] = [0, 0]
    private var windowCount: Int = 0
    private var windowIndex: Int = 0

    public init() {
        self.lastCheckpoint = ProcessInfo.processInfo.systemUptime
    }

    /// Records `bytes` transferred and updates instant/smoothed speed at 1-second checkpoints.
    public func record(bytes: Int64) {
        guard bytes >= 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }

        bytesSinceCheckpoint += bytes
        let elapsed = max(0.001, now - lastCheckpoint)
        let moment = Double(bytesSinceCheckpoint) / elapsed

        if elapsed >= 1.0 {
            instantSpeed = moment
            averageSpeed = (averageSpeed * Double(sampleCount) + moment) / Double(sampleCount + 1)
            sampleCount += 1
            pushSampleLocked(moment)
            lastCheckpoint = now
            bytesSinceCheckpoint = 0
        } else if sampleCount == 0 && elapsed >= 0.25 {
            instantSpeed = moment
            smoothedSpeed = moment
        }
    }

    /// Returns the most recent instantaneous speed (bytes/sec), decaying to 0 if idle > 2s.
    public func instantBps() -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        let elapsed = now - lastCheckpoint
        if elapsed >= 1.0 {
            let moment = Double(bytesSinceCheckpoint) / max(0.001, elapsed)
            instantSpeed = moment
            pushSampleLocked(moment)
            lastCheckpoint = now
            bytesSinceCheckpoint = 0
        }
        return instantSpeed
    }

    /// Returns the 2-second ring-buffer smoothed speed (bytes/sec) suitable for UI display.
    public func smoothedBps() -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        let elapsed = now - lastCheckpoint
        if elapsed >= 1.0 {
            let moment = Double(bytesSinceCheckpoint) / max(0.001, elapsed)
            instantSpeed = moment
            pushSampleLocked(moment)
            lastCheckpoint = now
            bytesSinceCheckpoint = 0
        }
        return smoothedSpeed
    }

    public func averageBps() -> Double {
        lock.withLock { averageSpeed }
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        lastCheckpoint = ProcessInfo.processInfo.systemUptime
        bytesSinceCheckpoint = 0
        sampleCount = 0
        instantSpeed = 0
        averageSpeed = 0
        smoothedSpeed = 0
        window = [0, 0]
        windowCount = 0
        windowIndex = 0
    }

    private func pushSampleLocked(_ sample: Double) {
        window[windowIndex] = sample
        windowIndex = (windowIndex + 1) % window.count
        if windowCount < window.count { windowCount += 1 }
        var sum: Double = 0
        for i in 0..<windowCount { sum += window[i] }
        smoothedSpeed = windowCount > 0 ? sum / Double(windowCount) : 0
    }
}
