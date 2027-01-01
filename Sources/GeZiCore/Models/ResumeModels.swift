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

/// A single byte-range chunk persisted inside a `.geziresume` file.
/// Represents inclusive byte range `[start, end]` with `position` bytes already written from `start`.
public struct ResumeChunk: Codable, Equatable, Sendable {
    public var start: Int64
    public var end: Int64
    /// Number of bytes already downloaded within `[start, end]`.
    public var position: Int64

    public init(start: Int64, end: Int64, position: Int64 = 0) {
        self.start = start
        self.end = end
        self.position = position
    }

    public var length: Int64 {
        end >= start ? (end - start + 1) : 0
    }

    public var remaining: Int64 {
        max(0, length - position)
    }

    public var isDone: Bool {
        position >= length
    }

    public var nextByteOffset: Int64 {
        start + position
    }
}

/// Complete persisted resume state stored alongside the destination file (`<dest>.geziresume`).
public struct ResumeState: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var totalBytes: Int64
    public var validator: String
    public var sourceKey: String
    public var savedAtUtc: Date
    public var chunks: [ResumeChunk]
    /// Optional diagnostic metadata line preserved across sessions.
    public var diagnostics: String
    /// Encrypted direct-link + request-header snapshot (via `LinkSnapshot.pack`) for offline/fallback resume.
    public var linkSnapshot: String

    public init(
        version: Int = ResumeState.currentVersion,
        totalBytes: Int64 = 0,
        validator: String = "",
        sourceKey: String = "",
        savedAtUtc: Date = Date(),
        chunks: [ResumeChunk] = [],
        diagnostics: String = "",
        linkSnapshot: String = ""
    ) {
        self.version = version
        self.totalBytes = totalBytes
        self.validator = validator
        self.sourceKey = sourceKey
        self.savedAtUtc = savedAtUtc
        self.chunks = chunks
        self.diagnostics = diagnostics
        self.linkSnapshot = linkSnapshot
    }

    public var downloadedBytes: Int64 {
        chunks.reduce(0) { $0 + min($1.length, max(0, $1.position)) }
    }

    public var isComplete: Bool {
        isUsable() && chunks.allSatisfy(\.isDone) && downloadedBytes == totalBytes
    }

    /// Validates full contiguous coverage `[0, totalBytes - 1]` with valid chunk bounds.
    public func isUsable() -> Bool {
        guard totalBytes > 0, !chunks.isEmpty else { return false }
        let sorted = chunks.sorted { $0.start < $1.start }
        var expected: Int64 = 0
        for c in sorted {
            if c.start != expected { return false }
            if c.end < c.start { return false }
            if c.position < 0 || c.position > c.length { return false }
            expected = c.end + 1
        }
        return expected == totalBytes
    }

    /// True if chunks cover the full `[0, totalBytes - 1]` range with no gaps or overlaps.
    public func coversAll() -> Bool {
        isUsable()
    }

    /// Absorbs small gaps (`<= maxGapBytes`) into preceding unfinished chunks or fills gaps with fresh pending chunks
    /// so a single missing segment never invalidates multi-GB resume progress.
    public mutating func normalizeGaps(maxGapBytes: Int64 = 16 * 1024 * 1024) {
        guard totalBytes > 0, !chunks.isEmpty else { return }
        let sorted = chunks
            .filter { $0.start >= 0 && $0.end >= $0.start && $0.start < totalBytes }
            .map { c -> ResumeChunk in
                let clampedEnd = min(totalBytes - 1, c.end)
                let len = clampedEnd - c.start + 1
                let clampedPos = min(len, max(0, c.position))
                return ResumeChunk(start: c.start, end: clampedEnd, position: clampedPos)
            }
            .sorted { $0.start < $1.start }

        var fixed: [ResumeChunk] = []
        var cursor: Int64 = 0
        for var c in sorted {
            if c.start > cursor {
                let gap = c.start - cursor
                if gap <= maxGapBytes, var last = fixed.last, !last.isDone {
                    last.end = c.start - 1
                    fixed[fixed.count - 1] = last
                } else {
                    fixed.append(ResumeChunk(start: cursor, end: c.start - 1, position: 0))
                }
            } else if c.start < cursor {
                // Trim overlap from the front
                let overlap = cursor - c.start
                if cursor > c.end { continue }
                c.start = cursor
                c.position = max(0, c.position - overlap)
                c.position = min(c.length, c.position)
            }
            fixed.append(c)
            cursor = c.end + 1
        }
        if cursor < totalBytes {
            fixed.append(ResumeChunk(start: cursor, end: totalBytes - 1, position: 0))
        }
        chunks = fixed
    }

    /// Convenience alias filling any remaining gaps with fresh pending chunks.
    public mutating func fillGapsWithPendingChunks() {
        normalizeGaps(maxGapBytes: 0)
    }
}

/// Canonical source-key builder and matcher (`"<totalOr?>|<panRaw>|<fid>"`),
/// with backward compatibility for legacy `"<panKey>:<fid>:<size>"` keys.
public enum SourceKeyRule {
    public static func build(size: Int64, panKind: PanKind, fid: String) -> String {
        let sizeToken = size > 0 ? "\(size)" : "?"
        return "\(sizeToken)|\(panKind.rawValue)|\(fid)"
    }

    public static func same(_ a: String?, _ b: String?) -> Bool {
        let lhs = (a ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = (b ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }

        guard let pa = parse(lhs), let pb = parse(rhs) else { return false }
        guard pa.pan == pb.pan, pa.fid == pb.fid else { return false }
        if let sa = pa.size, let sb = pb.size {
            return sa == sb
        }
        return true
    }

    private struct ParsedKey {
        let size: Int64?
        let pan: Int
        let fid: String
    }

    private static func parse(_ key: String) -> ParsedKey? {
        if key.contains("|") {
            let parts = key.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 3, let pan = Int(parts[1]) else { return nil }
            let size = parts[0] == "?" ? nil : Int64(parts[0])
            let fid = parts.dropFirst(2).joined(separator: "|")
            guard !fid.isEmpty else { return nil }
            return ParsedKey(size: size, pan: pan, fid: fid)
        }
        // Legacy format: "<panKey>:<fid>:<size>"
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 3, let size = Int64(parts.last ?? "") {
            let panStr = String(parts[0]).lowercased()
            let pan: Int? = {
                switch panStr {
                case "quark": return PanKind.quark.rawValue
                case "uc": return PanKind.uc.rawValue
                case "aliyun": return PanKind.aliyun.rawValue
                case "xunlei": return PanKind.xunlei.rawValue
                default: return Int(panStr)
                }
            }()
            if let pan {
                let fid = parts.dropFirst().dropLast().joined(separator: ":")
                if !fid.isEmpty {
                    return ParsedKey(size: size > 0 ? size : nil, pan: pan, fid: fid)
                }
            }
        }
        return nil
    }
}

/// Guards resume validity against false resets (CDN ETag rotation, transient file-stat hiccups)
/// while enforcing safety margins for partially flushed chunks.
public enum ResumeGuard {
    /// Returns true if an existing resume state can safely continue even when the remote CDN
    /// rotated `ETag` / `Last-Modified` after a link refresh, provided `sourceKey` still matches.
    public static func validatorUsable(
        oldValidator: String?,
        nowValidator: String?,
        oldSourceKey: String?,
        nowSourceKey: String?
    ) -> Bool {
        let oldV = (oldValidator ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let nowV = (nowValidator ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if oldV.isEmpty { return true }
        if !nowV.isEmpty && oldV == nowV { return true }
        return SourceKeyRule.same(oldSourceKey, nowSourceKey)
    }

    /// Computes a 4 KB-aligned safety rollback margin (`>= 64 KB`) for partially written chunks on crash recovery.
    public static func resumeSafetyMargin(batchBytes: Int64 = 4 * 1024 * 1024, partialChunks: Int = 1) -> Int64 {
        let minMargin: Int64 = 64 * 1024
        let perChunk = max(minMargin, min(512 * 1024, batchBytes / Int64(max(1, partialChunks))))
        return ((perChunk + 4095) / 4096) * 4096
    }

    /// Checks whether the on-disk destination file exists and has a plausible byte length for `state`.
    public static func dataFileMatchesResume(state: ResumeState, path: String) -> Bool {
        let fm = FileManager.default
        for attempt in 0..<3 {
            if let attrs = try? fm.attributesOfItem(atPath: path),
               let fileSize = (attrs[.size] as? NSNumber)?.int64Value {
                if state.totalBytes > 0 {
                    return fileSize >= min(state.totalBytes, state.downloadedBytes) && fileSize <= state.totalBytes
                }
                return fileSize >= state.downloadedBytes
            }
            if attempt < 2 {
                Thread.sleep(forTimeInterval: attempt == 0 ? 0.10 : 0.15)
            }
        }
        return false
    }
}

/// Controls when `.geziresume` snapshots may be written (never periodically while paused).
public enum ResumeSnapshotPolicy {
    public static func shouldSave(paused: Bool, finalSave: Bool) -> Bool {
        if finalSave { return true }
        return !paused
    }

    public static func clampToFlushed(position: Int64, flushedPosition: Int64) -> Int64 {
        max(0, min(position, flushedPosition))
    }
}

/// Decision for whether an existing `.geziresume` state can safely be reused.
public enum ResumeDecision: Equatable, Sendable {
    case resume(ResumeState, validatorChanged: Bool = false)
    case restart(reason: String)
}

/// Evaluates whether an on-disk `.geziresume` matches the incoming download job.
public enum ResumePolicy {
    public static func evaluate(
        existing: ResumeState?,
        expectedTotalBytes: Int64,
        expectedValidator: String?,
        expectedSourceKey: String?
    ) -> ResumeDecision {
        guard var state = existing else {
            return .restart(reason: "无续传记录")
        }
        if !state.isUsable() {
            state.normalizeGaps()
        }
        guard state.isUsable() else {
            return .restart(reason: "续传记录损坏或分片不连续")
        }
        if expectedTotalBytes > 0 && state.totalBytes != expectedTotalBytes {
            return .restart(reason: "文件总长已变化（本地 \(state.totalBytes) != 远端 \(expectedTotalBytes)）")
        }
        if let expKey = expectedSourceKey, !expKey.isEmpty, !state.sourceKey.isEmpty,
           !SourceKeyRule.same(state.sourceKey, expKey) {
            return .restart(reason: "源文件指纹不一致")
        }
        let oldV = state.validator.trimmingCharacters(in: .whitespacesAndNewlines)
        let newV = (expectedValidator ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let validatorChanged = !oldV.isEmpty && !newV.isEmpty && oldV != newV
        if !ResumeGuard.validatorUsable(
            oldValidator: oldV,
            nowValidator: newV,
            oldSourceKey: state.sourceKey,
            nowSourceKey: expectedSourceKey
        ) {
            return .restart(reason: "远端校验标识（ETag/Last-Modified）已变化且缺少一致的源文件指纹")
        }
        return .resume(state, validatorChanged: validatorChanged)
    }
}
