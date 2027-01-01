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

/// Semantic version comparison for release update checks (`v2.4.4`, `2.4.4-mac`, etc.).
public struct UpdateVersion: Comparable, Equatable, CustomStringConvertible, Codable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public var description: String { "\(major).\(minor).\(patch)" }
    public var tagString: String { "v\(major).\(minor).\(patch)" }

    public static func < (lhs: UpdateVersion, rhs: UpdateVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    public static func parse(_ raw: String?) -> UpdateVersion? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s = String(s.dropFirst())
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        let parts = s.split(separator: ".")
        guard parts.count >= 2 && parts.count <= 4 else { return nil }
        guard let maj = Int(parts[0]), let min = Int(parts[1]) else { return nil }
        let pat = parts.count >= 3 ? (Int(parts[2]) ?? -1) : 0
        guard maj >= 0, min >= 0, pat >= 0 else { return nil }
        return UpdateVersion(major: maj, minor: min, patch: pat)
    }
}

/// macOS release package asset name matcher (rejects `.sha256` checksum files).
public enum UpdateAsset {
    public static let namePrefix = "GeZi-v"

    public static let macOSSuffixes = [
        "-macos-arm64.dmg",
        "-macos-universal.dmg",
        "-macos-arm64.zip",
        "-macos-universal.zip",
        "-macos-x64.dmg",
        "-macos-x64.zip",
        "-macos.dmg",
        "-macos.zip",
    ]

    public static func isMacOSPackage(_ assetName: String?) -> Bool {
        guard let name = assetName, !name.isEmpty else { return false }
        let lower = name.lowercased()
        guard lower.hasPrefix(namePrefix.lowercased()) else { return false }
        if lower.hasSuffix(".sha256") || lower.hasSuffix(".txt") || lower.hasSuffix(".json") {
            return false
        }
        return macOSSuffixes.contains { lower.hasSuffix($0) }
    }

    public static func pickPackageName(from names: [String]) -> String? {
        #if arch(arm64)
        let preferredOrder = ["-macos-arm64.dmg", "-macos-universal.dmg", "-macos-arm64.zip", "-macos-universal.zip", "-macos.dmg", "-macos.zip"]
        #else
        let preferredOrder = ["-macos-x64.dmg", "-macos-universal.dmg", "-macos-x64.zip", "-macos-universal.zip", "-macos.dmg", "-macos.zip"]
        #endif
        for suffix in preferredOrder {
            if let hit = names.first(where: { isMacOSPackage($0) && $0.lowercased().hasSuffix(suffix) }) {
                return hit
            }
        }
        return names.first(where: { isMacOSPackage($0) })
    }
}

/// Parsed GitHub Release metadata.
public struct GitHubRelease: Equatable, Sendable {
    public var tagName: String
    public var version: UpdateVersion
    public var title: String
    public var body: String
    public var htmlUrl: String
    public var publishedAt: Date?
    public var assetName: String
    public var assetSize: Int64
    public var assetUrl: String

    public init(
        tagName: String,
        version: UpdateVersion,
        title: String,
        body: String,
        htmlUrl: String,
        publishedAt: Date? = nil,
        assetName: String = "",
        assetSize: Int64 = 0,
        assetUrl: String = ""
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.body = body
        self.htmlUrl = htmlUrl
        self.publishedAt = publishedAt
        self.assetName = assetName
        self.assetSize = assetSize
        self.assetUrl = assetUrl
    }
}

/// Checks GitHub Releases for the macOS repository (`sumomoshinqi/GeZi-downloader-macOS`),
/// with explicit request timeout and HTTP 403 rate-limit fallback to `/releases/latest` HTML redirect.
public final class GitHubReleaseChecker: Sendable {
    public static let currentVersion = UpdateVersion(major: 2, minor: 5, patch: 1)
    public static let repoOwner = "zhaobeichen-cn"
    public static let repoName = "GeZi-downloader-macOS-faster"
    public static let upstreamRepoUrl = "https://github.com/huaotem-bot/GeZi-downloader"
    public static let repoUrl = "https://github.com/\(repoOwner)/\(repoName)"
    public static let releasesPageUrl = "\(repoUrl)/releases"
    public static let latestWebUrl = "\(repoUrl)/releases/latest"
    public static let latestApiUrl = "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest"

    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 10) {
        self.timeout = timeout
    }

    public func findLatest() async -> GitHubRelease? {
        guard let url = URL(string: Self.latestApiUrl) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("GeZi-macOS-Updater (\(Self.repoUrl))", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        let result = await fetchWithTrueTimeout(request: req, timeout: timeout)
        if let (data, http) = result {
            if (200..<300).contains(http.statusCode), let parsed = Self.parse(data: data) {
                return parsed
            }
            let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
            if http.statusCode == 403 && remaining == "0" {
                return await fallbackWebLatest()
            }
            if http.statusCode == 403 || http.statusCode == 429 {
                return await fallbackWebLatest()
            }
        }
        return nil
    }

    /// Fallback when GitHub REST API is rate-limited: follows `/releases/latest` redirect to extract `/releases/tag/<tag>`.
    public func fallbackWebLatest() async -> GitHubRelease? {
        guard let url = URL(string: Self.latestWebUrl) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        guard let (_, http) = await fetchWithTrueTimeout(request: req, timeout: timeout) else {
            return nil
        }
        let finalStr = http.url?.absoluteString ?? http.value(forHTTPHeaderField: "Location") ?? ""
        return Self.parseTagFromRedirect(finalStr)
    }

    /// Extracts a minimal `GitHubRelease` from a redirected `/releases/tag/<tag>` URL.
    public static func parseTagFromRedirect(_ urlString: String) -> GitHubRelease? {
        guard let range = urlString.range(of: "/releases/tag/") else { return nil }
        var rawTag = String(urlString[range.upperBound...])
        if let end = rawTag.firstIndex(where: { $0 == "?" || $0 == "#" || $0 == "/" }) {
            rawTag = String(rawTag[..<end])
        }
        rawTag = rawTag.removingPercentEncoding ?? rawTag
        guard let version = UpdateVersion.parse(rawTag) else { return nil }
        return GitHubRelease(
            tagName: rawTag,
            version: version,
            title: "鸽子下载 \(rawTag)",
            body: "（GitHub API 限流，已通过网页回退检测到新版本，可点击下方按钮下载或前往发布页查看更新日志。）",
            htmlUrl: "\(releasesPageUrl)/tag/\(rawTag)"
        )
    }

    private func fetchWithTrueTimeout(request: URLRequest, timeout: TimeInterval) async -> (Data, HTTPURLResponse)? {
        let secs = max(2.0, timeout)
        return await withTaskGroup(of: (Data, HTTPURLResponse)?.self) { group in
            group.addTask {
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = secs
                config.timeoutIntervalForResource = secs
                let session = URLSession(configuration: config)
                defer { session.finishTasksAndInvalidate() }
                do {
                    let (data, resp) = try await session.data(for: request)
                    guard let http = resp as? HTTPURLResponse else { return nil }
                    return (data, http)
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    public static func parse(data: Data) -> GitHubRelease? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let tag = (obj["tag_name"] as? String) ?? ""
        guard let version = UpdateVersion.parse(tag) else { return nil }

        let title = (obj["name"] as? String) ?? tag
        let body = (obj["body"] as? String) ?? ""
        let htmlUrl = (obj["html_url"] as? String) ?? releasesPageUrl

        var pubDate: Date? = nil
        if let pubStr = obj["published_at"] as? String {
            let iso = ISO8601DateFormatter()
            pubDate = iso.date(from: pubStr)
        }

        let assets = (obj["assets"] as? [[String: Any]]) ?? []
        let assetNames = assets.compactMap { $0["name"] as? String }
        var pickedName = ""
        var pickedSize: Int64 = 0
        var pickedUrl = ""
        if let chosen = UpdateAsset.pickPackageName(from: assetNames),
           let entry = assets.first(where: { ($0["name"] as? String) == chosen }) {
            pickedName = chosen
            pickedSize = (entry["size"] as? NSNumber)?.int64Value ?? 0
            pickedUrl = (entry["browser_download_url"] as? String) ?? ""
        }

        return GitHubRelease(
            tagName: tag,
            version: version,
            title: title,
            body: body,
            htmlUrl: htmlUrl,
            publishedAt: pubDate,
            assetName: pickedName,
            assetSize: pickedSize,
            assetUrl: pickedUrl
        )
    }
}

/// Redacted diagnostics report generator for troubleshooting without leaking credentials.
public enum DiagnosticsPack {
    public static func buildReport(
        appVersion: String,
        speedTier: SpeedTier,
        panThreads: [PanKind: Int],
        concurrentTasks: Int,
        downloadDir: String,
        recentLogs: [String],
        maxTotalSpeedKBps: Int = 0,
        memoryBufferMB: Int = 0,
        diskMediaLabel: String = "",
        panProtocols: [PanKind: PanProtocolMode] = [:]
    ) -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64 (Apple Silicon)"
        #else
        let arch = "x86_64 (Intel)"
        #endif

        var lines: [String] = []
        lines.append("=== GeZi for macOS 脱敏诊断报告 ===")
        lines.append("生成时间: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("应用版本: \(appVersion)")
        lines.append("系统环境: macOS \(os) | \(arch)")
        lines.append("速度档位: \(speedTier.name) (上限 \(speedTier.ceiling))")
        lines.append("同时任务: \(concurrentTasks)")
        lines.append("全局限速: \(maxTotalSpeedKBps > 0 ? "\(maxTotalSpeedKBps) KB/s" : "不限速")")
        lines.append("写盘缓存: \(memoryBufferMB > 0 ? "\(memoryBufferMB) MB" : "自动")")
        if !diskMediaLabel.isEmpty {
            lines.append("目标磁盘: \(diskMediaLabel)")
        }
        lines.append("下载目录: \(downloadDir.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
        lines.append("四网盘并发: 夸克=\(panThreads[.quark] ?? 512) UC=\(panThreads[.uc] ?? 256) 阿里=\(panThreads[.aliyun] ?? 64) 迅雷=\(panThreads[.xunlei] ?? 8)")
        if !panProtocols.isEmpty {
            let pStr = PanKind.allCases.map { "\($0.shortName)=\((panProtocols[$0] ?? .auto).name)" }.joined(separator: " ")
            lines.append("协议策略: \(pStr)")
        }
        lines.append("")
        lines.append("--- 最近运行日志（已自动脱敏） ---")
        for log in recentLogs.suffix(300) {
            lines.append(LogRedactor.redact(log))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
