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

/// Inclusive byte interval `[start, end]` inside a file.
public struct ByteRange: Equatable, Sendable {
    public let start: Int64
    public let end: Int64

    public init(start: Int64, end: Int64) {
        self.start = start
        self.end = end
    }

    public var length: Int64 { end >= start ? (end - start + 1) : 0 }
    public var isEmpty: Bool { end < start }
}

/// Merged `[start, end]` interval union tracking every byte accepted by `SharedFileWriter`
/// (up to `defaultMaxSegments = 16384` disjoint segments).
public final class ChunkWriteLedger: @unchecked Sendable {
    public static let defaultMaxSegments = 16_384

    private let lock = NSLock()
    private var ranges: [ByteRange] = []
    private let maxSegments: Int
    private var _coveredBytes: Int64 = 0
    private var _recordedBytes: Int64 = 0
    private var _overflowed: Bool = false

    public init(maxSegments: Int = defaultMaxSegments) {
        self.maxSegments = maxSegments > 0 ? maxSegments : Self.defaultMaxSegments
        self.ranges.reserveCapacity(64)
    }

    public var overflowed: Bool { lock.withLock { _overflowed } }
    public var coveredBytes: Int64 { lock.withLock { _coveredBytes } }
    public var recordedBytes: Int64 { lock.withLock { _recordedBytes } }

    public func record(position: Int64, length: Int64) {
        guard position >= 0, length > 0 else { return }
        lock.lock()
        defer { lock.unlock() }

        _recordedBytes += length
        guard !_overflowed else { return }

        var start = position
        var end = position + length - 1

        // Binary search for first range with range.start > start
        var lo = 0
        var hi = ranges.count - 1
        while lo <= hi {
            let mid = lo + ((hi - lo) >> 1)
            if ranges[mid].start <= start {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        var idx = lo

        // Merge with previous range if adjacent or overlapping
        if idx > 0 && ranges[idx - 1].end + 1 >= start {
            idx -= 1
            if ranges[idx].start < start { start = ranges[idx].start }
            if ranges[idx].end > end { end = ranges[idx].end }
            _coveredBytes -= ranges[idx].length
            ranges.remove(at: idx)
        }

        // Merge all subsequent ranges that overlap or touch [start, end]
        while idx < ranges.count && ranges[idx].start <= end + 1 {
            if ranges[idx].end > end { end = ranges[idx].end }
            _coveredBytes -= ranges[idx].length
            ranges.remove(at: idx)
        }

        if ranges.count >= maxSegments {
            _overflowed = true
            return
        }

        ranges.insert(ByteRange(start: start, end: end), at: idx)
        _coveredBytes += (end - start + 1)
    }

    public func covers(from: Int64, to: Int64) -> Bool {
        if to < from { return true }
        let start = max(Int64(0), from)
        lock.lock()
        defer { lock.unlock() }
        guard !_overflowed else { return false }

        guard let idx = rangeIndexContaining(start) else { return false }
        return ranges[idx].end >= to
    }

    /// Returns the largest contiguous readable offset starting at `from` bounded by `from + limit`
    /// (or `from - 1` if `from` itself is not covered).
    public func readableEnd(from: Int64, limit: Int64) -> Int64 {
        let start = max(Int64(0), from)
        let cap = limit > 0 ? (start.addingReportingOverflow(limit).overflow ? Int64.max : start + limit) : start
        lock.lock()
        defer { lock.unlock() }
        guard !_overflowed, let idx = rangeIndexContaining(start) else {
            return start - 1
        }
        return min(ranges[idx].end, cap)
    }

    public func snapshot() -> [ByteRange] {
        lock.withLock { ranges }
    }

    public func reset() {
        lock.lock()
        ranges.removeAll(keepingCapacity: true)
        _coveredBytes = 0
        _recordedBytes = 0
        _overflowed = false
        lock.unlock()
    }

    private func rangeIndexContaining(_ offset: Int64) -> Int? {
        var lo = 0
        var hi = ranges.count - 1
        var idx = -1
        while lo <= hi {
            let mid = lo + ((hi - lo) >> 1)
            if ranges[mid].start <= offset {
                idx = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard idx >= 0, ranges[idx].end >= offset else { return nil }
        return idx
    }
}

/// Unified shared-file concurrent writer using POSIX `pwrite` with:
/// - Embedded `ChunkWriteLedger` for streaming playback & completion audits
/// - Bounded memory backpressure with 75% low-watermark resume
/// - Pause/resume write gate (never writes queued packets to disk while paused)
/// - Contiguous run coalescing up to a reusable 4 MB slice buffer before `pwrite`
/// - Honest `flushAll(force:timeoutMs:)` drain verification (`fsync` only on `force == true`)
public actor SharedFileWriter {
    private struct Packet {
        let offset: Int64
        let data: Data
        var endOffset: Int64 { offset + Int64(data.count) }
    }

    public static let mergeSliceMaxBytes = 4 * 1024 * 1024
    private static let mergeSliceStepBytes = 256 * 1024

    public let path: String
    public let isHdd: Bool
    public let ledger = ChunkWriteLedger()

    private var maxBufferBytes: Int64
    private let flushThresholdBytes: Int64
    private let flushThresholdPackets: Int

    private var fd: Int32 = -1
    private var pending: [Packet] = []
    private var bufferedBytes: Int64 = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _writesPaused = false
    private var closed = false
    private var writeError: Error?
    private var mergeBuffer: [UInt8] = []

    public init(path: String, totalBytes: Int64, isResume: Bool, isHdd: Bool, maxBufferBytes: Int64 = 0) throws {
        self.path = path
        self.isHdd = isHdd
        let initialCap = maxBufferBytes > 0 ? maxBufferBytes : DownloadSizing.memoryBufferBytes(isHdd: isHdd)
        self.maxBufferBytes = max(DownloadSizing.minPerTaskBufferBytes, initialCap)
        self.flushThresholdBytes = isHdd ? DownloadSizing.hddBatchMaxBytes : (8 * 1024 * 1024)
        self.flushThresholdPackets = isHdd ? DownloadSizing.hddBatchMaxCount : 128

        let dir = (path as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        let flags: Int32 = isResume ? (O_CREAT | O_RDWR) : (O_CREAT | O_RDWR | O_TRUNC)
        let opened = open(path, flags, 0o644)
        guard opened >= 0 else {
            throw PanApiError("无法打开目标文件写入：\(String(cString: strerror(errno)))")
        }
        self.fd = opened

        if totalBytes > 0 {
            var st = stat()
            let curSize: Int64 = (fstat(opened, &st) == 0) ? st.st_size : 0
            if !isResume || curSize < totalBytes {
                if ftruncate(opened, off_t(totalBytes)) != 0 {
                    close(opened)
                    self.fd = -1
                    throw PanApiError("磁盘空间不足或预分配文件失败：\(String(cString: strerror(errno)))")
                }
            }
        }
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    public var writesPaused: Bool { _writesPaused }

    public func pauseWrites() {
        _writesPaused = true
    }

    public func resumeWrites() {
        _writesPaused = false
        wakeWaitersIfBelowWatermark()
    }

    public func updateMaxBufferBytes(_ newCap: Int64) {
        let clamped = max(DownloadSizing.minPerTaskBufferBytes, newCap)
        maxBufferBytes = clamped
        wakeWaitersIfBelowWatermark()
    }

    /// Enqueues a write packet at exact file `offset`.
    /// Applies 75% low-watermark backpressure when `bufferedBytes >= maxBufferBytes`.
    public func write(offset: Int64, data: Data) async throws {
        if let err = writeError { throw err }
        guard !closed, fd >= 0 else { throw PanApiError("文件写入器已关闭") }
        guard !data.isEmpty else { return }

        while bufferedBytes >= maxBufferBytes && !closed {
            await withCheckedContinuation { cont in
                waiters.append(cont)
            }
        }
        if let err = writeError { throw err }
        guard !closed, fd >= 0 else { throw PanApiError("文件写入器已关闭") }

        pending.append(Packet(offset: offset, data: data))
        bufferedBytes += Int64(data.count)
        ledger.record(position: offset, length: Int64(data.count))

        if !_writesPaused && (bufferedBytes >= flushThresholdBytes || pending.count >= flushThresholdPackets) {
            try flushBatch()
        }
    }

    /// Direct synchronous-style bypass write used for MP4 `moov` prefetch and playback rescue ranges.
    /// Returns `true` ONLY when `pwrite` succeeded; records into `ledger` only on success.
    public func writeBypass(offset: Int64, data: Data) async -> Bool {
        guard !closed, fd >= 0, !data.isEmpty, offset >= 0 else { return false }
        do {
            try pwriteAll(fd: fd, offset: offset, data: data)
            ledger.record(position: offset, length: Int64(data.count))
            return true
        } catch {
            return false
        }
    }

    /// Honest flush drain check:
    /// - If `!force && writesPaused`, returns `false` without resuming writes.
    /// - If `force`, resumes writes, drains all buffered packets, and calls `fsync(fd)`.
    /// - Returns `true` if queue is completely drained within `timeoutMs`.
    @discardableResult
    public func flushAll(force: Bool, timeoutMs: Int = 30_000) async throws -> Bool {
        if let err = writeError { throw err }
        guard fd >= 0 else { return true }
        if !force && _writesPaused {
            return false
        }
        if force {
            _writesPaused = false
        }

        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(100, timeoutMs)) / 1000.0
        try flushBatch()

        if ProcessInfo.processInfo.systemUptime > deadline && !pending.isEmpty {
            if force {
                throw PanApiError("刷盘等待超过 \(timeoutMs) ms，写队列仍未排空")
            }
            return false
        }

        if force && fd >= 0 {
            _ = fsync(fd)
        }
        return pending.isEmpty
    }

    /// Backward-compatible wrapper around `flushAll(force:timeoutMs:)`.
    public func flushAll(syncToDisk: Bool = false) async throws {
        _ = try await flushAll(force: syncToDisk, timeoutMs: 30_000)
    }

    public func closeWriter(syncToDisk: Bool = true) throws {
        defer {
            closed = true
            mergeBuffer.removeAll(keepingCapacity: false)
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
            wakeAllWaiters()
        }
        if fd >= 0 {
            _writesPaused = false
            try flushBatch()
            if syncToDisk {
                _ = fsync(fd)
            }
        }
    }

    private func wakeWaitersIfBelowWatermark() {
        let lowWatermark = (maxBufferBytes * 3) / 4
        if bufferedBytes <= lowWatermark || closed {
            wakeAllWaiters()
        }
    }

    private func wakeAllWaiters() {
        guard !waiters.isEmpty else { return }
        let w = waiters
        waiters.removeAll(keepingCapacity: true)
        for cont in w {
            cont.resume()
        }
    }

    /// Sorts pending packets by offset and coalesces adjacent/overlapping runs into contiguous
    /// slices up to 4 MB using a reusable buffer before issuing `pwrite`.
    private func flushBatch() throws {
        guard !pending.isEmpty, fd >= 0 else {
            wakeWaitersIfBelowWatermark()
            return
        }
        var batch = pending
        pending.removeAll(keepingCapacity: true)
        bufferedBytes = 0
        wakeWaitersIfBelowWatermark()

        if batch.count == 1 {
            try pwriteAll(fd: fd, offset: batch[0].offset, data: batch[0].data)
            return
        }

        batch.sort { lhs, rhs in
            if lhs.offset != rhs.offset { return lhs.offset < rhs.offset }
            return lhs.endOffset < rhs.endOffset
        }

        var i = 0
        while i < batch.count {
            let head = batch[i]
            let segStart = head.offset
            var segEnd = head.endOffset

            var j = i + 1
            while j < batch.count && batch[j].offset <= segEnd {
                if batch[j].endOffset > segEnd {
                    segEnd = batch[j].endOffset
                }
                j += 1
            }

            if j == i + 1 {
                try pwriteAll(fd: fd, offset: head.offset, data: head.data)
            } else {
                var sliceStart = segStart
                while sliceStart < segEnd {
                    let sliceLen = Int(min(Int64(Self.mergeSliceMaxBytes), segEnd - sliceStart))
                    ensureMergeBuffer(capacity: sliceLen)
                    copyRunSlice(batch: batch, from: i, to: j, sliceStart: sliceStart, sliceLen: sliceLen)
                    try pwriteRaw(fd: fd, offset: sliceStart, buffer: mergeBuffer, length: sliceLen)
                    sliceStart += Int64(sliceLen)
                }
            }

            i = j
        }
    }

    private func ensureMergeBuffer(capacity: Int) {
        if mergeBuffer.count >= capacity { return }
        let stepped = ((capacity + Self.mergeSliceStepBytes - 1) / Self.mergeSliceStepBytes) * Self.mergeSliceStepBytes
        let want = min(Self.mergeSliceMaxBytes, max(Self.mergeSliceStepBytes, stepped))
        mergeBuffer = [UInt8](repeating: 0, count: want)
    }

    private func copyRunSlice(batch: [Packet], from: Int, to: Int, sliceStart: Int64, sliceLen: Int) {
        let sliceEnd = sliceStart + Int64(sliceLen)
        mergeBuffer.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            for k in from..<to {
                let p = batch[k]
                let pStart = p.offset
                let pEnd = p.endOffset
                if pEnd <= sliceStart || pStart >= sliceEnd { continue }

                let copyStart = max(pStart, sliceStart)
                let copyEnd = min(pEnd, sliceEnd)
                let len = Int(copyEnd - copyStart)
                let srcOff = Int(copyStart - pStart)
                let dstOff = Int(copyStart - sliceStart)
                p.data.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress else { return }
                    memcpy(dstBase.advanced(by: dstOff), srcBase.advanced(by: srcOff), len)
                }
            }
        }
    }

    private func pwriteRaw(fd: Int32, offset: Int64, buffer: [UInt8], length: Int) throws {
        var errOut: Error?
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < length {
                let n = Darwin.pwrite(fd, base.advanced(by: written), length - written, off_t(offset + Int64(written)))
                if n < 0 {
                    if errno == EINTR { continue }
                    errOut = PanApiError("写盘失败：\(String(cString: strerror(errno)))")
                    return
                }
                if n == 0 {
                    errOut = PanApiError("写盘失败：写入 0 字节")
                    return
                }
                written += n
            }
        }
        if let errOut {
            writeError = errOut
            throw errOut
        }
    }

    private func pwriteAll(fd: Int32, offset: Int64, data: Data) throws {
        var errOut: Error?
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), data.count - written, off_t(offset + Int64(written)))
                if n < 0 {
                    if errno == EINTR { continue }
                    errOut = PanApiError("写盘失败：\(String(cString: strerror(errno)))")
                    return
                }
                if n == 0 {
                    errOut = PanApiError("写盘失败：写入 0 字节")
                    return
                }
                written += n
            }
        }
        if let errOut {
            writeError = errOut
            throw errOut
        }
    }
}
