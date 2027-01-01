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

/// Atomic `.geziresume` persistence using the exact upstream `GZRESUME 1` line format,
/// including `diag`, encrypted `linksnap`, trailing CRC-32/ISO-HDLC integrity check,
/// and non-destructive stale archiving.
public enum FileResumeStore {
    public static let magic = "GZRESUME"
    public static let fileExtension = ".geziresume"

    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    public static func statePath(for destinationPath: String) -> String {
        destinationPath + fileExtension
    }

    public static func load(for destinationPath: String) -> ResumeState? {
        let path = statePath(for: destinationPath)
        guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let text = String(data: rawData, encoding: .utf8) else {
            return nil
        }

        // Verify trailing CRC-32/ISO-HDLC if present (backward compatible with legacy files without crc)
        let bodyText: String
        if let (crcLineStart, expectedCrc) = findTrailingCrc(in: text) {
            let prefixStr = String(text[..<crcLineStart])
            let actualCrc = crc32Hex(Data(prefixStr.utf8))
            guard actualCrc.caseInsensitiveCompare(expectedCrc) == .orderedSame else {
                return nil
            }
            bodyText = prefixStr
        } else {
            bodyText = text
        }

        let lines = bodyText.components(separatedBy: .newlines)
        guard lines.count >= 3 else { return nil }

        let head = lines[0].trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard head.count >= 2, head[0] == magic,
              let ver = Int(head[1]), ver == ResumeState.currentVersion else {
            return nil
        }

        var state = ResumeState(version: ver)
        var chunks: [ResumeChunk] = []

        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let sp = line.firstIndex(of: " ") else { return nil }
            let tag = String(line[..<sp])
            let rest = String(line[line.index(after: sp)...]).trimmingCharacters(in: .whitespaces)

            switch tag {
            case "total":
                guard let total = Int64(rest) else { return nil }
                state.totalBytes = total
            case "validator":
                state.validator = decodeB64(rest)
            case "sourcekey":
                state.sourceKey = decodeB64(rest)
            case "diag":
                state.diagnostics = decodeB64(rest)
            case "linksnap":
                state.linkSnapshot = rest
            case "crc":
                break
            case "saved":
                if let rawVal = Int64(rest) {
                    // Handle both epoch ms (~1.7e12) and .NET ticks (~6.3e17)
                    if rawVal > 100_000_000_000_000 {
                        let unixSec = Double(rawVal - 621_355_968_000_000_000) / 10_000_000.0
                        state.savedAtUtc = Date(timeIntervalSince1970: unixSec)
                    } else {
                        state.savedAtUtc = Date(timeIntervalSince1970: Double(rawVal) / 1000.0)
                    }
                }
            case "chunk":
                let parts = rest.split(separator: " ")
                guard parts.count >= 3,
                      let start = Int64(parts[0]),
                      let end = Int64(parts[1]),
                      let pos = Int64(parts[2]) else {
                    return nil
                }
                chunks.append(ResumeChunk(start: start, end: end, position: pos))
            default:
                break
            }
        }

        state.chunks = chunks
        if !state.isUsable() && state.coversAll() {
            state.fillGapsWithPendingChunks()
        }
        return state.isUsable() ? state : nil
    }

    public static func save(_ state: ResumeState, for destinationPath: String) {
        guard !state.chunks.isEmpty else { return }
        var lines: [String] = []
        lines.reserveCapacity(state.chunks.count + 9)
        lines.append("\(magic) \(state.version)")
        lines.append("total \(state.totalBytes)")
        lines.append("validator \(encodeB64(state.validator))")
        lines.append("sourcekey \(encodeB64(state.sourceKey))")
        lines.append("saved \(Int64(state.savedAtUtc.timeIntervalSince1970 * 1000))")
        lines.append("diag \(encodeB64(state.diagnostics))")
        if !state.linkSnapshot.isEmpty {
            let cleanSnap = state.linkSnapshot.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
            lines.append("linksnap \(cleanSnap)")
        }
        for c in state.chunks {
            lines.append("chunk \(c.start) \(c.end) \(c.position)")
        }

        let bodyString = lines.joined(separator: "\n") + "\n"
        let bodyData = Data(bodyString.utf8)
        let crc = crc32Hex(bodyData)
        var payload = bodyData
        payload.append(Data("crc \(crc)\n".utf8))

        let path = statePath(for: destinationPath)
        let tmp = "\(path).\(UUID().uuidString.replacingOccurrences(of: "-", with: "")).tmp"

        let fd = open(tmp, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else { return }
        var wroteAll = false
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < payload.count {
                let n = Darwin.write(fd, base.advanced(by: written), payload.count - written)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return
                }
                written += n
            }
            wroteAll = (fsync(fd) == 0)
        }
        close(fd)

        if wroteAll {
            if rename(tmp, path) != 0 {
                unlink(tmp)
            }
        } else {
            unlink(tmp)
        }
    }

    public static func clear(for destinationPath: String) {
        let path = statePath(for: destinationPath)
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Non-destructively archives a mismatched or stale `.geziresume` file to
    /// `<dest>.geziresume.stale-yyyyMMddHHmmss` instead of deleting it.
    @discardableResult
    public static func archive(for destinationPath: String, reason: String = "") -> String? {
        _ = reason
        let path = statePath(for: destinationPath)
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return nil }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMddHHmmss"
        let stamp = df.string(from: Date())

        var target = "\(path).stale-\(stamp)"
        var seq = 1
        while fm.fileExists(atPath: target) {
            target = "\(path).stale-\(stamp)-\(seq)"
            seq += 1
        }
        do {
            try fm.moveItem(atPath: path, toPath: target)
            return target
        } catch {
            return nil
        }
    }

    public static func crc32Hex(_ data: Data) -> String {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            for i in 0..<count {
                let idx = Int((crc ^ UInt32(ptr[i])) & 0xFF)
                crc = crc32Table[idx] ^ (crc >> 8)
            }
        }
        return String(format: "%08x", crc ^ 0xFFFF_FFFF)
    }

    private static func findTrailingCrc(in text: String) -> (String.Index, String)? {
        guard !text.isEmpty else { return nil }
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch == "\n" || ch == "\r" {
                end = prev
            } else {
                break
            }
        }
        guard end > text.startIndex else { return nil }

        var lineStart = text.startIndex
        if let nl = text[..<end].lastIndex(of: "\n") {
            lineStart = text.index(after: nl)
        }
        guard lineStart < end else { return nil }

        let lastLine = text[lineStart..<end].trimmingCharacters(in: .whitespaces)
        guard lastLine.hasPrefix("crc ") else { return nil }
        let hex = String(lastLine.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        guard hex.count == 8 else { return nil }
        return (lineStart, hex)
    }

    private static func encodeB64(_ s: String) -> String {
        guard !s.isEmpty else { return "" }
        return Data(s.utf8).base64EncodedString()
    }

    private static func decodeB64(_ s: String) -> String {
        guard !s.isEmpty, let d = Data(base64Encoded: s) else { return "" }
        return String(data: d, encoding: .utf8) ?? ""
    }
}
