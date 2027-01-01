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

/// Per-task independent connection allocator (v2.5.1: each task gets full `perFileCap` up to `2048`
/// without cross-task dilution, fixing the Quark 512 -> 256 bug).
public enum ThreadAllocator {
    public static let defaultBudget = 2048
    public static let minPerFile = 4

    public static func allocate(
        sizes: [Int64],
        perFileCap: Int,
        budget: Int = defaultBudget,
        minPerFile: Int = minPerFile,
        concurrency: Int = 1
    ) -> [Int] {
        _ = budget
        _ = minPerFile
        _ = concurrency
        guard !sizes.isEmpty else { return [] }
        let each = min(max(1, perFileCap), defaultBudget)
        return Array(repeating: each, count: sizes.count)
    }
}

/// Adaptive chunk planner with size-tiered segment lengths and 1 MB head-zone prioritization
/// (port of upstream `ChunkSplitter.cs`).
public enum ChunkSplitter {
    public static let maxRealConcurrency = 2048

    /// Caps requested concurrency based on file size so small files do not spin idle workers.
    public static func usefulConcurrency(totalBytes: Int64, requested: Int) -> Int {
        let req = requested > 0 ? min(requested, maxRealConcurrency) : 1
        guard totalBytes > 0 else { return req }
        let minSeg: Int64
        if totalBytes < 8 * 1024 * 1024 {
            minSeg = 512 * 1024
        } else if totalBytes < 64 * 1024 * 1024 {
            minSeg = 256 * 1024
        } else {
            minSeg = 128 * 1024
        }
        var useful = totalBytes / minSeg
        if useful < 1 { useful = 1 }
        if useful > Int64(maxRealConcurrency) { useful = Int64(maxRealConcurrency) }
        return min(req, Int(useful))
    }

    /// Splits `[0, totalBytes - 1]` into contiguous, ascending byte ranges with size-tiered segments
    /// and a 1 MB head zone (for files >= 8 MB) to accelerate start-of-file playback.
    public static func split(
        totalBytes: Int64,
        threads: Int,
        zoomHead: Bool = false,
        seqMaxSegBytes: Int64 = 0
    ) -> [(start: Int64, end: Int64)] {
        guard totalBytes > 0 else { return [] }

        let eff = max(1, min(threads > 0 ? threads : 1, maxRealConcurrency))

        let minSegBytes: Int64
        if totalBytes < 8 * 1024 * 1024 {
            minSegBytes = 512 * 1024
        } else if totalBytes < 64 * 1024 * 1024 {
            minSegBytes = 256 * 1024
        } else {
            minSegBytes = 128 * 1024
        }

        let maxSegBytes: Int64
        if totalBytes < 32 * 1024 * 1024 {
            maxSegBytes = 1 * 1024 * 1024
        } else if totalBytes < 256 * 1024 * 1024 {
            maxSegBytes = 2 * 1024 * 1024
        } else if totalBytes < 2 * 1024 * 1024 * 1024 {
            maxSegBytes = 8 * 1024 * 1024
        } else {
            maxSegBytes = 16 * 1024 * 1024
        }

        let maxPartsGuard: Int64 = 65_536

        var seg = totalBytes / (Int64(eff) * 8)
        if seg < minSegBytes { seg = minSegBytes }
        if seg > maxSegBytes { seg = maxSegBytes }
        if zoomHead && seqMaxSegBytes > 0 && seg > seqMaxSegBytes {
            seg = max(minSegBytes, seqMaxSegBytes)
        }
        if seg < 1 { seg = 1 }

        var n = (totalBytes + seg - 1) / seg
        if n < 1 { n = 1 }
        if n > maxPartsGuard { n = maxPartsGuard }

        let finalSeg = max(Int64(1), (totalBytes + n - 1) / n)

        // Head-zone finer slicing for files >= 8 MB (1 MB head segments up to min(64 MB, total / 4))
        let headZoneMinTotal: Int64 = 8 * 1024 * 1024
        let headZoneMaxBytes: Int64 = 64 * 1024 * 1024
        let headSegDefault: Int64 = 1 * 1024 * 1024
        let headMaxParts: Int64 = 256

        if totalBytes >= headZoneMinTotal {
            let headZone = min(headZoneMaxBytes, totalBytes / 4)
            var headSeg = headSegDefault
            var headParts: Int64
            if zoomHead {
                let minHeadSeg: Int64 = 32 * 1024
                let zoomParts = Int64(max(2, min(512, eff)))
                headSeg = max(minHeadSeg, min(headSegDefault, headZone / zoomParts))
                headParts = max(2, min(zoomParts, headZone / headSeg))
            } else {
                headParts = min(headMaxParts, headZone / headSeg)
            }

            let headEnd = headParts * headSeg - 1
            let remainTotal = totalBytes - (headEnd + 1)
            if headParts >= 2 && remainTotal >= minSegBytes {
                var result: [(start: Int64, end: Int64)] = []
                result.reserveCapacity(Int(headParts + n))
                var cursor: Int64 = 0
                for _ in 0..<headParts {
                    result.append((cursor, cursor + headSeg - 1))
                    cursor += headSeg
                }
                while cursor < totalBytes {
                    let e = min(cursor + finalSeg - 1, totalBytes - 1)
                    result.append((cursor, e))
                    cursor = e + 1
                }
                return result
            }
        }

        var parts: [(start: Int64, end: Int64)] = []
        parts.reserveCapacity(Int(n))
        for i in 0..<n {
            let s = i * finalSeg
            if s >= totalBytes { break }
            let e = min(s + finalSeg - 1, totalBytes - 1)
            parts.append((s, e))
        }
        return parts
    }
}
