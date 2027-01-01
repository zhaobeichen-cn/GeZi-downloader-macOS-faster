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

/// Log visibility tiers matching upstream v2.5.1 (Simple UI / Detailed UI / Disk-only Trace).
public enum LogLevel: Int, Codable, CaseIterable, Identifiable, Sendable {
    case simple = 0
    case detailed = 1
    case trace = 2

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .simple: return "简单"
        case .detailed: return "详细"
        case .trace: return "追踪"
        }
    }
}

/// Classifies log lines for Simple vs Detailed view filtering and ensures protocol summaries `[h1]`/`[h2]`
/// appear in Detailed view rather than being silently hidden.
public enum LogClassify {
    private static let diagnosticPrefixes = [
        "[调试]", "[警告]", "[?]", "[诊断]", "[信息] 续传命中", "[信息] 收尾",
        "[卡顿]", "[慢操作]", "[资源]", "[耗时]", "[h1]", "[h2]", "[信息] 分片",
    ]

    public static func isDiagnosticOnly(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if diagnosticPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return true
        }
        if trimmed.contains("连接租约") || trimmed.contains("[h1]") || trimmed.contains("[h2]") {
            return true
        }
        return false
    }

    public static func level(of line: String) -> LogLevel {
        isDiagnosticOnly(line) ? .detailed : .simple
    }

    public static func shouldDisplay(line: String, isDetailFlag: Bool, verboseMode: Bool) -> Bool {
        if verboseMode { return true }
        if isDetailFlag { return false }
        return !isDiagnosticOnly(line)
    }
}
