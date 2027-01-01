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

/// Global download concurrency scheduler managing max concurrent tasks, per-physical-disk
/// concurrency budgets (`DiskConnBudget`), live memory-buffer redistribution (`DownloadSizing`),
/// transport cleanup, and streaming playback forwarding.
public actor DownloadScheduler {
    private var maxConcurrentTasks: Int
    private var runningIds: Set<UUID> = []
    private var waiters: [(id: UUID, cont: CheckedContinuation<Void, Never>)] = []

    /// Number of running tasks per physical disk key (`DiskMedia.physicalVolumeKey`).
    private var diskRunning: [String: Int] = [:]
    private var taskDiskKey: [UUID: String] = [:]
    private var taskIsHdd: [UUID: Bool] = [:]

    /// Registry of active downloaders for live memory-buffer updates and playback forwarding.
    private var activeDownloaders: [UUID: FusionDownloader] = [:]

    public init(maxConcurrentTasks: Int = 3) {
        self.maxConcurrentTasks = max(1, min(16, maxConcurrentTasks))
    }

    public func updateMaxConcurrentTasks(_ count: Int) {
        maxConcurrentTasks = max(1, min(16, count))
        wakeWaiters()
    }

    public func acquireSlot(for id: UUID) async {
        if runningIds.count < maxConcurrentTasks {
            runningIds.insert(id)
            DownloadSizing.activeTasks = runningIds.count
            return
        }
        await withCheckedContinuation { cont in
            waiters.append((id, cont))
        }
    }

    public func releaseSlot(for id: UUID) {
        runningIds.remove(id)
        leaveDisk(for: id)
        activeDownloaders.removeValue(forKey: id)
        DownloadSizing.activeTasks = runningIds.count

        let taskKey = id.uuidString
        AdaptiveChunkTransport.shared.forgetTask(taskKey)
        SpeedReconnectGovernor.shared.forget(taskId: taskKey)

        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.cont.resume()
        }
        wakeWaiters()
        updateMemoryBufferLimits()
    }

    public var activeCount: Int { runningIds.count }

    // MARK: - Physical Disk Concurrency Accounting

    /// Registers a task on the physical disk of `destinationPath` and returns effective HDD concurrency info.
    @discardableResult
    public func enterDisk(for id: UUID, destinationPath: String) -> (diskKey: String, tasksOnDisk: Int, isHdd: Bool) {
        if let prev = taskDiskKey[id] {
            let prevCount = max(0, (diskRunning[prev] ?? 1) - 1)
            if prevCount == 0 { diskRunning.removeValue(forKey: prev) } else { diskRunning[prev] = prevCount }
        }
        let diskKey = DiskMedia.physicalVolumeKey(forPath: destinationPath)
        let isHdd = DiskMedia.treatsAsHdd(forPath: destinationPath)
        let nextCount = (diskRunning[diskKey] ?? 0) + 1
        diskRunning[diskKey] = nextCount
        taskDiskKey[id] = diskKey
        taskIsHdd[id] = isHdd
        return (diskKey, nextCount, isHdd)
    }

    public func leaveDisk(for id: UUID) {
        guard let key = taskDiskKey.removeValue(forKey: id) else { return }
        taskIsHdd.removeValue(forKey: id)
        let remaining = max(0, (diskRunning[key] ?? 1) - 1)
        if remaining == 0 {
            diskRunning.removeValue(forKey: key)
        } else {
            diskRunning[key] = remaining
        }
    }

    public func tasksRunningOnDisk(forPath path: String) -> Int {
        let key = DiskMedia.physicalVolumeKey(forPath: path)
        return diskRunning[key] ?? 0
    }

    /// Applies `DiskConnBudget` (default HDD cap 32, clamping downward only) for `destinationPath`.
    public func effectiveConnections(
        requested: Int,
        destinationPath: String,
        hddCap: Int = DiskConnBudget.defaultHddCap
    ) -> Int {
        let isHdd = DiskMedia.treatsAsHdd(forPath: destinationPath)
        let diskCap = DiskConnBudget.diskCapFor(isHdd: isHdd, hddCap: hddCap)
        guard diskCap > 0 else { return max(1, requested) }
        let diskKey = DiskMedia.physicalVolumeKey(forPath: destinationPath)
        let tasksOnDisk = max(1, diskRunning[diskKey] ?? 1)
        let softCap = DiskConnBudget.softCap(diskCap: diskCap, tasksOnDisk: tasksOnDisk)
        return DiskConnBudget.apply(want: requested, softCap: softCap)
    }

    // MARK: - Active Downloader Registry & Live Memory Buffer Redistribution

    public func registerActiveDownloader(_ downloader: FusionDownloader, for id: UUID) {
        activeDownloaders[id] = downloader
        DownloadSizing.activeTasks = max(runningIds.count, activeDownloaders.count)
        updateMemoryBufferLimits()
    }

    public func unregisterActiveDownloader(for id: UUID) {
        activeDownloaders.removeValue(forKey: id)
        DownloadSizing.activeTasks = max(runningIds.count, activeDownloaders.count)
        updateMemoryBufferLimits()
    }

    public func activeDownloader(for id: UUID) -> FusionDownloader? {
        activeDownloaders[id]
    }

    /// Recomputes per-task memory write buffer cap via `DownloadSizing` and applies it live to all active downloaders.
    public func updateMemoryBufferLimits() {
        for (id, downloader) in activeDownloaders {
            let isHdd = taskIsHdd[id] ?? false
            let newCap = DownloadSizing.memoryBufferBytes(isHdd: isHdd)
            downloader.setMemoryBufferBytes(newCap)
        }
    }

    // MARK: - Streaming Playback Forwarding

    public func pointIndexAt(taskId: UUID, from: Int64, to: Int64) {
        activeDownloaders[taskId]?.pointIndexAt(from: from, to: to)
    }

    public func setPlaybackFollow(taskId: UUID, anchor: Int64) {
        activeDownloaders[taskId]?.setPlaybackFollow(anchor: anchor)
    }

    public func clearPlaybackFollow(taskId: UUID) {
        activeDownloaders[taskId]?.clearPlaybackFollow()
    }

    public func nudgeChunkAt(taskId: UUID, offset: Int64) {
        activeDownloaders[taskId]?.nudgeChunkAt(offset: offset)
    }

    public func rescueRange(taskId: UUID, from: Int64, to: Int64) {
        activeDownloaders[taskId]?.rescueRange(from: from, to: to)
    }

    public func flushForPlayback(taskId: UUID, timeoutMs: Int = 3000) async -> Bool {
        guard let dl = activeDownloaders[taskId] else { return false }
        return await dl.flushForPlayback(timeoutMs: timeoutMs)
    }

    public func isRangeDownloaded(taskId: UUID, from: Int64, to: Int64) async -> Bool {
        guard let dl = activeDownloaders[taskId] else { return false }
        return await dl.isRangeDownloaded(from: from, to: to)
    }

    public func readableEndFrom(taskId: UUID, from: Int64, limit: Int64) async -> Int64 {
        guard let dl = activeDownloaders[taskId] else { return from - 1 }
        return await dl.readableEndFrom(from: from, limit: limit)
    }

    private func wakeWaiters() {
        while runningIds.count < maxConcurrentTasks && !waiters.isEmpty {
            let next = waiters.removeFirst()
            runningIds.insert(next.id)
            DownloadSizing.activeTasks = runningIds.count
            next.cont.resume()
        }
    }
}
