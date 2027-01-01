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

/// Policy governing delayed automatic retry for connection-failed tasks (3 min x 2 rounds).
public enum AutoRetryPolicy {
    public static let delaySeconds: TimeInterval = 180
    public static let maxRounds: Int = 2

    public static func shouldRetry(retryable: Bool, roundsDone: Int, sinceFailure: TimeInterval) -> Bool {
        guard retryable else { return false }
        guard roundsDone >= 0 && roundsDone < maxRounds else { return false }
        return sinceFailure >= delaySeconds
    }
}

/// Classifies task/transport errors into retryable vs permanent failures so length mismatches,
/// disk-full conditions, and permission errors never enter infinite retry loops.
public enum RetryPolicy {
    private static let nonRetryableMarkers = [
        "长度不符", "预览流", "截断内容", "空间不足", "磁盘空间不足",
        "拒绝访问", "目标文件不存在", "权限不足", "operation not permitted",
        "no space left", "permission denied", "invalid url", "无效下载地址",
    ]

    public static func isRetryableFailure(_ message: String) -> Bool {
        let lower = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return true }
        return !nonRetryableMarkers.contains { lower.contains($0) }
    }

    public static func isTransportIo(_ error: Error) -> Bool {
        if error is URLError { return true }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain || ns.domain == NSURLErrorDomain {
            return true
        }
        let desc = error.localizedDescription.lowercased()
        return desc.contains("timeout") || desc.contains("超时") || desc.contains("eof")
            || desc.contains("中断") || desc.contains("reset") || desc.contains("closed")
    }

    public static func isRetryableHttpStatus(_ status: Int) -> Bool {
        status == 408 || status == 429 || (500...599).contains(status)
    }
}

/// Bounded bucketed byte-buffer pool reducing heap churn during high-concurrency streaming & coalesced writes.
public final class ByteArrayPool: @unchecked Sendable {
    public static let shared = ByteArrayPool()
    public static let maxPerSize = 32
    public static let maxPooledSize = 1 * 1024 * 1024
    public static let maxTotalBytes = 32 * 1024 * 1024

    private let lock = NSLock()
    private var buckets: [Int: [[UInt8]]] = [:]
    private var totalBytes: Int = 0

    public init() {}

    public func rent(_ size: Int) -> [UInt8] {
        guard size > 0 else { return [] }
        if size <= Self.maxPooledSize {
            lock.lock()
            if var list = buckets[size], let buf = list.popLast() {
                buckets[size] = list
                totalBytes = max(0, totalBytes - size)
                lock.unlock()
                return buf
            }
            lock.unlock()
        }
        return [UInt8](repeating: 0, count: size)
    }

    public func returnBuffer(_ buf: [UInt8]) {
        let size = buf.count
        guard size > 0, size <= Self.maxPooledSize else { return }
        lock.lock()
        defer { lock.unlock() }
        guard totalBytes + size <= Self.maxTotalBytes else { return }
        var list = buckets[size] ?? []
        guard list.count < Self.maxPerSize else { return }
        list.append(buf)
        buckets[size] = list
        totalBytes += size
    }

    public func clear() {
        lock.lock()
        buckets.removeAll()
        totalBytes = 0
        lock.unlock()
    }
}
