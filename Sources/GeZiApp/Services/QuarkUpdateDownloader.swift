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
import GeZiProviders
import GeZiDownloadEngine

public enum UpdateDownloadSource: String, Sendable {
    case github = "GitHub"
    case quark = "夸克网盘"
}

public enum UpdateDownloadPhase: Equatable, Sendable {
    case idle
    case resolving(String)
    case downloading
    case completed(path: String)
    case failed(String)
    case cancelled
}

public struct UpdateDownloadState: Equatable, Sendable {
    public var versionTag: String
    public var source: UpdateDownloadSource
    public var fileName: String
    public var destinationPath: String
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var speedBps: Double
    public var phase: UpdateDownloadPhase

    public var progressFraction: Double {
        if case .completed = phase { return 1.0 }
        guard totalBytes > 0 else { return 0 }
        return min(0.999, max(0, Double(downloadedBytes) / Double(totalBytes)))
    }

    public var isRunning: Bool {
        switch phase {
        case .resolving, .downloading: return true
        default: return false
        }
    }
}

/// Independent update-package downloader supporting GitHub Releases and Quark direct share
/// (save -> download -> clean ONLY on completion; never enters main task queue or PendingStore).
@MainActor
public final class QuarkUpdateDownloader {
    public static let officialQuarkShareUrl = "https://pan.quark.cn/s/8e1d86190e5c"

    private var activeDownloader: FusionDownloader?
    private var activeTask: Task<Void, Never>?
    private var cachedSavedFid: String?
    private var cachedSavedFileName: String?

    public init() {}

    public func cancel() {
        activeDownloader?.cancel()
        activeTask?.cancel()
        activeDownloader = nil
        activeTask = nil
    }

    public func start(
        release: GitHubRelease,
        source: UpdateDownloadSource,
        downloadDir: String,
        quarkClient: QuarkClient?,
        quarkCookie: String,
        quarkThreads: Int,
        useSystemProxy: Bool,
        journal: StoredCleanupJournal,
        onState: @escaping @MainActor (UpdateDownloadState) -> Void,
        onLog: @escaping @MainActor (String) -> Void
    ) {
        cancel()

        var state = UpdateDownloadState(
            versionTag: release.tagName,
            source: source,
            fileName: release.assetName.isEmpty ? "GeZi-\(release.tagName).dmg" : release.assetName,
            destinationPath: "",
            downloadedBytes: 0,
            totalBytes: release.assetSize,
            speedBps: 0,
            phase: .resolving("正在解析\(source.rawValue)更新包…")
        )
        onState(state)

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let resolved: (url: String, fileName: String, size: Int64, headers: [String: String], savedFid: String?, refresher: FusionDownloader.LinkRefresher?)
                switch source {
                case .github:
                    guard !release.assetUrl.isEmpty else {
                        throw PanApiError("当前 Release 未附带 macOS 安装包直链，请前往 GitHub 发布页查看")
                    }
                    let fname = release.assetName.isEmpty ? "GeZi-\(release.tagName)-macos.dmg" : release.assetName
                    resolved = (release.assetUrl, fname, release.assetSize, ["User-Agent": "GeZi-macOS-Updater"], nil, nil)

                case .quark:
                    resolved = try await self.resolveQuarkUpdatePackage(
                        quarkClient: quarkClient,
                        quarkCookie: quarkCookie,
                        journal: journal,
                        onLog: onLog
                    )
                }

                if Task.isCancelled {
                    state.phase = .cancelled
                    onState(state)
                    return
                }

                let dest = PathUtil.safeDestinationPath(baseDir: downloadDir, relativePath: resolved.fileName)
                state.fileName = resolved.fileName
                state.destinationPath = dest
                state.totalBytes = resolved.size

                // Already downloaded with exact matching size?
                if resolved.size > 0,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: dest),
                   let existingSize = (attrs[.size] as? NSNumber)?.int64Value,
                   existingSize == resolved.size {
                    state.downloadedBytes = resolved.size
                    state.phase = .completed(path: dest)
                    onState(state)
                    if let sid = resolved.savedFid, let q = quarkClient {
                        await self.cleanupQuarkSaved(sid: sid, quarkClient: q, journal: journal, onLog: onLog)
                    }
                    return
                }

                state.phase = .downloading
                onState(state)

                let spec = DownloadJobSpec(
                    panKind: .quark,
                    fileName: resolved.fileName,
                    destinationPath: dest,
                    initialUrl: resolved.url,
                    expectedSize: resolved.size,
                    sourceKey: SourceKeyRule.build(size: resolved.size, panKind: .quark, fid: "update-\(release.tagName)"),
                    headers: resolved.headers,
                    maxConnections: max(4, min(16, quarkThreads)),
                    hddMaxConnections: 16,
                    strictVerify: false,
                    useSystemProxy: useSystemProxy
                )

                let downloader = FusionDownloader(
                    spec: spec,
                    refreshLink: resolved.refresher,
                    onProgress: { snap in
                        Task { @MainActor in
                            state.downloadedBytes = snap.downloadedBytes
                            if snap.totalBytes > 0 { state.totalBytes = snap.totalBytes }
                            state.speedBps = snap.displaySpeedBps > 0 ? snap.displaySpeedBps : snap.speedBps
                            onState(state)
                        }
                    },
                    onLog: { msg in
                        Task { @MainActor in onLog("[更新] \(msg)") }
                    }
                )
                self.activeDownloader = downloader

                let outcome = await downloader.run()
                self.activeDownloader = nil

                switch outcome {
                case .completed(let total, _, _):
                    state.downloadedBytes = total
                    if total > 0 { state.totalBytes = total }
                    state.speedBps = 0
                    state.phase = .completed(path: dest)
                    onState(state)
                    onLog("[更新] 更新包下载完成：\(resolved.fileName)")
                    // Clean up Quark temporary transfer ONLY on completed download
                    if let sid = resolved.savedFid, let q = quarkClient {
                        await self.cleanupQuarkSaved(sid: sid, quarkClient: q, journal: journal, onLog: onLog)
                    }
                case .cancelled:
                    state.speedBps = 0
                    state.phase = .cancelled
                    onState(state)
                case .paused:
                    state.speedBps = 0
                    state.phase = .cancelled
                    onState(state)
                case .failed(let reason, _):
                    state.speedBps = 0
                    state.phase = .failed(reason)
                    onState(state)
                    onLog("[更新] 更新包下载失败：\(reason)")
                }
            } catch {
                state.speedBps = 0
                state.phase = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
                onState(state)
                onLog("[更新] 解析更新包失败：\(error.localizedDescription)")
            }
        }
    }

    private func cleanupQuarkSaved(
        sid: String,
        quarkClient: QuarkClient,
        journal: StoredCleanupJournal,
        onLog: @escaping @MainActor (String) -> Void
    ) async {
        await quarkClient.cleanupStored(ids: [sid])
        journal.forgetStored(panKind: .quark, ids: [sid])
        if cachedSavedFid == sid {
            cachedSavedFid = nil
            cachedSavedFileName = nil
        }
        onLog("[更新] 已清理夸克网盘临时更新包转存副本")
    }

    private func resolveQuarkUpdatePackage(
        quarkClient: QuarkClient?,
        quarkCookie: String,
        journal: StoredCleanupJournal,
        onLog: @escaping @MainActor (String) -> Void
    ) async throws -> (url: String, fileName: String, size: Int64, headers: [String: String], savedFid: String?, refresher: FusionDownloader.LinkRefresher?) {
        guard let shareRef = PanUrlParser.parse(Self.officialQuarkShareUrl) else {
            throw PanApiError("内置夸克更新分享链接无效")
        }
        let client = quarkClient ?? QuarkClient(cookie: quarkCookie, kind: .quark)

        // Recursively scan up to depth 3 for the highest-version macOS package
        let candidates = try await collectShareFiles(client: client, shareRef: shareRef, parentFid: "0", depth: 0, maxDepth: 3)
        let macPackages: [(entry: PanFileEntry, ver: UpdateVersion)] = candidates.compactMap { entry in
            guard UpdateAsset.isMacOSPackage(entry.name),
                  let ver = extractVersion(from: entry.name) else { return nil }
            return (entry, ver)
        }
        guard let best = macPackages.max(by: { $0.ver < $1.ver }),
              best.ver > GitHubReleaseChecker.currentVersion else {
            throw PanApiError("夸克更新目录中未找到高于 v\(GitHubReleaseChecker.currentVersion) 的 macOS 安装包，请使用 GitHub 下载")
        }

        let profile = PanClientProfile.for(.quark)
        var headers: [String: String] = [
            "User-Agent": profile.downloadUserAgent,
            "Referer": profile.referer,
            "Origin": profile.origin,
        ]
        profile.applyHeaders(to: &headers)
        if !quarkCookie.isEmpty { headers["Cookie"] = quarkCookie }

        // If Quark is logged in: prefer save-then-download-then-clean (v2.5.1 fix for Quark internal error)
        if client.isLoggedIn {
            if let reused = cachedSavedFid, cachedSavedFileName == best.entry.name {
                if let links = try? await client.getOwnDownloadLinks(files: [PanFileEntry(fid: reused, name: best.entry.name, size: best.entry.size)]),
                   let first = LinkPick.firstUsable(links) {
                    let ref: FusionDownloader.LinkRefresher = {
                        let ls = try await client.getOwnDownloadLinks(files: [PanFileEntry(fid: reused, name: best.entry.name, size: best.entry.size)])
                        guard let u = LinkPick.firstUsable(ls)?.downloadUrl else { throw PanApiError("更新包续链失败") }
                        return u
                    }
                    return (first.downloadUrl, best.entry.name, best.entry.size, headers, reused, ref)
                }
            }

            do {
                let links = try await client.getShareDownloadLinks(shareRef: shareRef, files: [best.entry], transferFree: false)
                if let first = LinkPick.firstUsable(links) {
                    let saved = first.storedId ?? first.storedFileId
                    if let saved, !saved.isEmpty {
                        cachedSavedFid = saved
                        cachedSavedFileName = best.entry.name
                        journal.noteStored(panKind: .quark, storedId: saved)
                    }
                    let ref: FusionDownloader.LinkRefresher = {
                        if let saved, !saved.isEmpty {
                            let ls = try await client.getOwnDownloadLinks(files: [PanFileEntry(fid: saved, name: best.entry.name, size: best.entry.size)])
                            if let u = LinkPick.firstUsable(ls)?.downloadUrl { return u }
                        }
                        let ls = try await client.getShareDownloadLinks(shareRef: shareRef, files: [best.entry], transferFree: true)
                        guard let u = LinkPick.firstUsable(ls)?.downloadUrl else { throw PanApiError("更新包续链失败") }
                        return u
                    }
                    return (first.downloadUrl, best.entry.name, best.entry.size, headers, saved, ref)
                }
            } catch {
                // Only fall back to transfer-free if capacity insufficient or transfer failed before saving
                if QuarkClient.isCapacityMessage(error.localizedDescription) || cachedSavedFid == nil {
                    onLog("[更新] 夸克转存失败（\(error.localizedDescription)），尝试免转存直链…")
                } else {
                    throw error
                }
            }
        }

        // Fallback: transfer-free direct link
        let links = try await client.getShareDownloadLinks(shareRef: shareRef, files: [best.entry], transferFree: true)
        guard let first = LinkPick.firstUsable(links) else {
            throw PanApiError("无法从夸克获取更新包直链，请尝试 GitHub 下载")
        }
        let ref: FusionDownloader.LinkRefresher = {
            let ls = try await client.getShareDownloadLinks(shareRef: shareRef, files: [best.entry], transferFree: true)
            guard let u = LinkPick.firstUsable(ls)?.downloadUrl else { throw PanApiError("更新包免转存续链失败") }
            return u
        }
        return (first.downloadUrl, best.entry.name, best.entry.size, headers, nil, ref)
    }

    private func collectShareFiles(
        client: QuarkClient,
        shareRef: PanShareRef,
        parentFid: String,
        depth: Int,
        maxDepth: Int
    ) async throws -> [PanFileEntry] {
        let items = try await client.listShare(shareRef: shareRef, parentFid: parentFid)
        var out: [PanFileEntry] = []
        for item in items {
            if item.isDir && depth < maxDepth {
                if let sub = try? await collectShareFiles(client: client, shareRef: shareRef, parentFid: item.fid, depth: depth + 1, maxDepth: maxDepth) {
                    out.append(contentsOf: sub)
                }
            } else if !item.isDir {
                out.append(item)
            }
        }
        return out
    }

    private func extractVersion(from fileName: String) -> UpdateVersion? {
        let pattern = #"v?(\d+\.\d+\.\d+)"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let ns = fileName as NSString
        guard let m = re.firstMatch(in: fileName, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        return UpdateVersion.parse(ns.substring(with: m.range(at: 1)))
    }
}
