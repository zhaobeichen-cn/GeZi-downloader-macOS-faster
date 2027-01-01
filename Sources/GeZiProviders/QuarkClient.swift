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

/// Quark & UC shared `ucpro` backend client.
/// Handles cookie jar merging, single-flight `__puus` renewal, 401/412 backoff retry,
/// share listing/probing, transfer-free and transfer-based downloads, own drive browsing,
/// storage quota, and file deletion.
public final class QuarkClient: PanProvider, PanLegacyTempCleaner {
    public let kind: PanKind
    private let apiBase: String
    private let pr: String
    private let accountUrl: String
    private let configUrl: String
    private let session: URLSession

    private let stateLock = NSLock()
    private var cookies: [String: String] = [:]
    private var _accountName: String = ""
    private var _accountSig: String = ""
    private var _avatarUrl: String = ""
    private var _lastError: String = ""
    private var _loginState: PanLoginState = .unknown
    private var lastPuusRefreshAt: Date = .distantPast
    private var refreshingPuus: Task<Bool, Never>?

    public var onCookieChanged: ((String) -> Void)?

    private static let sinkLock = NSLock()
    private static var _cookieRotatedSink: (@Sendable (PanKind, String, String) -> Void)?
    /// Process-wide callback invoked `(kind, oldCookie, newCookie)` whenever Set-Cookie merging or `__puus` renewal mutates cookies.
    public static var cookieRotatedSink: (@Sendable (PanKind, String, String) -> Void)? {
        get { sinkLock.withLock { _cookieRotatedSink } }
        set { sinkLock.withLock { _cookieRotatedSink = newValue } }
    }

    public static let fastPathScore = 130
    private static let puusRefreshIntervalSeconds: TimeInterval = 90 * 60

    public init(cookie: String = "", kind: PanKind = .quark, apiBase: String? = nil, accountUrl: String? = nil) {
        self.kind = (kind == .uc) ? .uc : .quark
        let isUc = (self.kind == .uc)
        self.apiBase = (apiBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            ?? (isUc ? UcConstants.apiBase : QuarkConstants.apiBase)
        self.pr = isUc ? UcConstants.pr : "ucpro"
        self.accountUrl = accountUrl ?? (isUc ? UcConstants.accountInfoUrl : QuarkConstants.accountUrl)
        self.configUrl = isUc ? UcConstants.configUrl : QuarkConstants.configUrl

        let parsed = CookieText.parse(CookieText.normalize(cookie))
        self.cookies = parsed

        let cfg = NetworkProxyOptions.makeSessionConfiguration(timeout: 30, maxConnectionsPerHost: 32, acceptCookies: false)
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public var displayName: String { kind.displayName }

    public var capabilities: PanCapabilities {
        PanCapabilities(
            transferFree: true,
            needsCaptcha: false,
            needsSignature: false,
            supportsPasscode: true,
            supportsSubFolder: true,
            requiresLogin: true,
            note: kind == .uc ? "与夸克同属 ucpro 后端；支持免转存与转存下载。" : "支持扫码登录、免转存（≤10MB）与转存下载。"
        )
    }

    public var isLoggedIn: Bool {
        !cookieString.isEmpty
    }

    public var cookieString: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return CookieText.join(cookies)
    }

    public var accountName: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _accountName
    }

    public var accountSig: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _accountSig
    }

    public var accountId: String {
        accountSig
    }

    public var loginState: PanLoginState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _loginState
    }

    public func setAccountSig(_ sig: String) {
        guard !sig.isEmpty else { return }
        stateLock.withLock { _accountSig = sig }
    }

    public func setAvatarUrl(_ url: String) {
        guard !url.isEmpty else { return }
        stateLock.withLock { _avatarUrl = url }
    }

    public var avatarUrl: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _avatarUrl
    }

    public var lastError: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastError
    }

    public func getCookieValue(named name: String) -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let lower = name.lowercased()
        for (k, v) in cookies where k.lowercased() == lower {
            return v
        }
        return nil
    }

    public func setCookie(name: String, value: String) {
        guard !name.isEmpty, !value.isEmpty else { return }
        stateLock.lock()
        cookies[name] = value
        stateLock.unlock()
    }

    // MARK: - Validation & Account

    public func validate() async -> (ok: Bool, nick: String) {
        setLoginState(.unknown)

        if kind == .uc {
            guard UcDriveClient.looksLikeCompleteUcCookie(cookieString) else {
                let err = "Cookie 不完整：需要同时包含非空的 __pus 与 __puus。"
                setLastError(err)
                setLoginState(.expired)
                return (false, "")
            }
            let ucNick = (await tryAccountInfo()) ?? ""
            let finalNick = ucNick.isEmpty ? "UC网盘用户" : ucNick
            stateLock.withLock {
                _accountName = finalNick
                _lastError = ""
                _loginState = .valid
            }
            return (true, finalNick)
        }

        if let nick = await tryAccountInfo() {
            stateLock.withLock {
                _lastError = ""
                _loginState = .valid
            }
            return (true, nick)
        }
        if await refreshPuus() {
            if let nick = await tryAccountInfo() {
                stateLock.withLock {
                    _lastError = ""
                    _loginState = .valid
                }
                return (true, nick)
            }
        }
        do {
            _ = try await listOwnDirFirstPage(parentId: "0")
            let nick = accountName.isEmpty ? "已登录用户" : accountName
            stateLock.withLock {
                _lastError = ""
                _loginState = .valid
            }
            return (true, nick)
        } catch {
            let verdict = PanLoginClassifier.classify(error: error)
            stateLock.withLock {
                _lastError = error.localizedDescription
                _loginState = verdict.state
            }
            return (false, "")
        }
    }

    /// Lightweight keep-alive heartbeat that refreshes `__puus` periodically and updates `loginState`
    /// without misclassifying transient 412/429/5xx/network errors as expired.
    public func keepAlive() async -> Bool {
        do {
            _ = try await listOwnDirFirstPage(parentId: "0")
            let shouldRefresh = stateLock.withLock {
                Date().timeIntervalSince(lastPuusRefreshAt) > Self.puusRefreshIntervalSeconds
            }
            if shouldRefresh {
                _ = await refreshPuus()
            }
            stateLock.withLock {
                _loginState = .valid
                _lastError = ""
            }
            return true
        } catch {
            let verdict = PanLoginClassifier.classify(error: error)
            stateLock.withLock {
                _loginState = verdict.state
                _lastError = error.localizedDescription
            }
            return false
        }
    }

    private func listOwnDirFirstPage(parentId: String) async throws -> [PanFileEntry] {
        let pdir = parentId.isEmpty ? "0" : parentId
        let query: [String: String] = [
            "pr": pr, "fr": "pc", "uc_param_str": "",
            "pdir_fid": pdir, "_page": "1", "_size": "1",
            "_fetch_total": "1", "_fetch_sub_dirs": "0",
            "_sort": "file_type:asc,updated_at:desc",
            "_fetch_full_path": "0", "fetch_all_file": "1",
            "fetch_risk_file_name": "1",
        ]
        let res = try await request(method: "GET", url: apiBase + "/1/clouddrive/file/sort", query: query)
        _ = try check(res, what: "读取网盘列表")
        let list = PanJson.asArray(PanJson.getPath(res, "data", "list")) ?? []
        return list.map { normalizeEntry($0, share: false) }
    }

    private func tryAccountInfo() async -> String? {
        do {
            let res = try await request(
                method: "GET",
                url: accountUrl,
                query: ["fr": "pc", "platform": "pc"],
                useWebUa: kind == .uc
            )
            guard let data = PanJson.asDict(PanJson.get(res, "data")), !data.isEmpty else {
                return nil
            }
            let nick = PanJson.asString(PanJson.get(data, "nickname"))
                ?? PanJson.asString(PanJson.get(data, "nick_name"))
                ?? "已登录用户"
            let sig = PanJson.asStringOrNumber(PanJson.get(data, "id"))
                ?? PanJson.asStringOrNumber(PanJson.get(data, "account_id"))
                ?? PanJson.asStringOrNumber(PanJson.get(data, "uid"))
                ?? PanJson.asStringOrNumber(PanJson.get(data, "user_id"))
                ?? nick
            let avatar = pickAvatarUrl(from: data) ?? ""

            stateLock.withLock {
                _accountName = nick
                if !sig.isEmpty { _accountSig = sig }
                if !avatar.isEmpty { _avatarUrl = avatar }
            }
            return nick
        } catch {
            return nil
        }
    }

    private func pickAvatarUrl(from data: [String: Any]) -> String? {
        let keys = ["avatarUri", "avatar_uri", "avatar", "avatar_url", "avatarUrl", "headimg", "icon"]
        for k in keys {
            if let v = PanJson.asString(data[k]), v.hasPrefix("http://") || v.hasPrefix("https://") {
                return v
            }
        }
        return nil
    }

    public func getSpace() async -> PanSpaceInfo {
        do {
            let res = try await request(
                method: "GET",
                url: apiBase + "/1/clouddrive/member",
                query: ["pr": pr, "fr": "pc"]
            )
            _ = try check(res, what: "查询网盘容量")
            let data = PanJson.get(res, "data")
            let total = pickPositive(data, keys: ["total_capacity", "secret_total_capacity", "total"])
            let used = pickPositive(data, keys: ["use_capacity", "secret_use_capacity", "used_capacity", "used"])
            return PanSpaceInfo(total: total, used: used)
        } catch {
            return PanSpaceInfo()
        }
    }

    // MARK: - Share Listing & Probing

    public func getStoken(pwdId: String, passcode: String) async throws -> String {
        let res = try await request(
            method: "POST",
            url: apiBase + "/1/clouddrive/share/sharepage/token",
            query: ["pr": pr, "fr": "pc"],
            body: ["pwd_id": pwdId, "passcode": passcode]
        )
        _ = try check(res, what: "获取分享凭证")
        return PanJson.asString(PanJson.getPath(res, "data", "stoken")) ?? ""
    }

    public func listShare(shareRef: PanShareRef, parentFid: String) async throws -> [PanFileEntry] {
        let stoken = try await getStoken(pwdId: shareRef.shareId, passcode: shareRef.passcode)
        guard !stoken.isEmpty else {
            throw PanApiError("分享链接无效或提取码错误（未取到分享凭证）。")
        }
        let pdir = parentFid.isEmpty ? "0" : parentFid
        var merged: [PanFileEntry] = []

        for page in 1...200 {
            let query: [String: String] = [
                "pr": pr, "fr": "pc",
                "pwd_id": shareRef.shareId, "stoken": stoken, "pdir_fid": pdir,
                "force": "0", "_page": "\(page)", "_size": "50",
                "_fetch_banner": "0", "_fetch_share": "0", "_fetch_total": "1",
                "_sort": "file_type:asc,updated_at:desc",
                "ver": "2", "fetch_share_full_path": "0",
            ]
            let res = try await request(method: "GET", url: apiBase + "/1/clouddrive/share/sharepage/detail", query: query)
            _ = try check(res, what: "读取分享列表")
            let list = PanJson.asArray(PanJson.getPath(res, "data", "list")) ?? []
            for item in list {
                merged.append(normalizeEntry(item, share: true))
            }
            let total = PanJson.asInt64(PanJson.getPath(res, "metadata", "_total"))
            if list.isEmpty || (total > 0 && Int64(merged.count) >= total) {
                break
            }
        }
        return merged
    }

    public func probeShare(shareRef: PanShareRef) async -> ShareProbeResult {
        guard !shareRef.shareId.isEmpty else {
            return ShareProbeResult(status: .unknown, reason: "分享 ID 为空", reasonKind: .temporarilyUnavailable)
        }
        do {
            let stoken = try await getStoken(pwdId: shareRef.shareId, passcode: shareRef.passcode)
            if stoken.isEmpty {
                return ShareProbeResult(
                    status: .unknown,
                    reason: "\(displayName)暂时判断不了（换不到分享凭证），过会儿再试",
                    reasonKind: .temporarilyUnavailable
                )
            }
            return ShareProbeResult(status: .alive, reason: "", reasonKind: .none)
        } catch {
            return ShareProbeClassifier.from(error: error)
        }
    }

    // MARK: - Share Download Links (Transfer-Free & Transfer)

    public func getShareDownloadLinks(
        shareRef: PanShareRef,
        files: [PanFileEntry],
        transferFree: Bool
    ) async throws -> [DownloadLink] {
        guard !files.isEmpty else { return [] }
        let stoken = try await getStoken(pwdId: shareRef.shareId, passcode: shareRef.passcode)
        guard !stoken.isEmpty else {
            throw PanApiError("分享链接无效或提取码错误（未取到分享凭证）。")
        }

        if transferFree {
            return try await fetchShareDirectLinks(shareRef: shareRef, stoken: stoken, files: files)
        }

        // Default reliable path: transfer into /GeZi folder -> get own links -> mark storedId for post-download cleanup
        let folderFid = try await ensureFolder(path: "/" + QuarkConstants.defaultFolder)
        let fids = files.map(\.fid)
        let tokens = files.map(\.token)
        let savedFids = try await saveShareAndGetFids(
            fidList: fids,
            tokenList: tokens,
            toPdirFid: folderFid,
            pwdId: shareRef.shareId,
            stoken: stoken
        )
        guard !savedFids.isEmpty else {
            throw PanApiError("转存完成但未返回新文件 ID。")
        }

        var links = try await getDownloadLinks(fids: savedFids)
        for i in 0..<links.count {
            let sid = i < savedFids.count ? savedFids[i] : links[i].fid
            links[i].storedId = sid
            if links[i].name.isEmpty, i < files.count {
                links[i].name = files[i].name
            }
            if links[i].size <= 0, i < files.count {
                links[i].size = files[i].size
            }
        }
        return links
    }

    private func fetchShareDirectLinks(
        shareRef: PanShareRef,
        stoken: String,
        files: [PanFileEntry]
    ) async throws -> [DownloadLink] {
        let profile = PanClientProfile.for(kind)
        let attempts: [[String: String]] = [
            profile.queryDictionary(extra: [("entry", "ft")]),
            profile.queryDictionary(extra: [("uc_param_str", "")]),
            profile.queryDictionary(extra: [("uc_param_str", ""), ("fr", "android")]),
        ]

        let body: [String: Any] = [
            "fids": files.map(\.fid),
            "fids_token": files.map(\.token),
            "pwd_id": shareRef.shareId,
            "stoken": stoken,
        ]

        var best: [DownloadLink]?
        var lastErr: String?
        for (idx, q) in attempts.enumerated() {
            do {
                let res = try await request(
                    method: "POST",
                    url: apiBase + "/1/clouddrive/file/download",
                    query: q,
                    body: body
                )
                _ = try check(res, what: "获取分享直链")
                let parsed = parseDownloadData(PanJson.get(res, "data"))
                if isUsable(parsed) {
                    if best == nil || totalScore(parsed) > totalScore(best!) {
                        best = parsed
                    }
                    if idx == 0 && avgScore(parsed) >= Double(Self.fastPathScore) && freshEnough(parsed) {
                        return parsed
                    }
                }
            } catch {
                lastErr = error.localizedDescription
            }
        }
        if let best { return best }
        throw PanApiError(lastErr ?? "获取分享直链失败（免转存仅支持 ≤10MB 小文件）")
    }

    // MARK: - Own Drive Browsing, Transfer & Deletion

    public func listOwnDir(parentId: String) async throws -> [PanFileEntry] {
        let pdir = parentId.isEmpty ? "0" : parentId
        var merged: [PanFileEntry] = []
        for page in 1...40 {
            let query: [String: String] = [
                "pr": pr, "fr": "pc", "uc_param_str": "",
                "pdir_fid": pdir, "_page": "\(page)", "_size": "50",
                "_fetch_total": "1", "_fetch_sub_dirs": "0",
                "_sort": "file_type:asc,updated_at:desc",
                "_fetch_full_path": "0", "fetch_all_file": "1",
                "fetch_risk_file_name": "1",
            ]
            let res = try await request(method: "GET", url: apiBase + "/1/clouddrive/file/sort", query: query)
            _ = try check(res, what: "读取网盘列表")
            let list = PanJson.asArray(PanJson.getPath(res, "data", "list")) ?? []
            for item in list {
                merged.append(normalizeEntry(item, share: false))
            }
            let total = PanJson.asInt64(PanJson.getPath(res, "metadata", "_total"))
            if list.isEmpty || (total > 0 && Int64(merged.count) >= total) {
                break
            }
        }
        return merged
    }

    public func getOwnDownloadLinks(files: [PanFileEntry]) async throws -> [DownloadLink] {
        guard !files.isEmpty else { return [] }
        return try await getDownloadLinks(fids: files.map(\.fid))
    }

    public func getDownloadLinks(fids: [String]) async throws -> [DownloadLink] {
        let profile = PanClientProfile.for(kind)
        let attempts: [[String: String]] = [
            profile.queryDictionary(extra: [("uc_param_str", "")]),
            profile.queryDictionary(extra: [("uc_param_str", ""), ("entry", "ft")]),
            profile.queryDictionary(extra: [("uc_param_str", ""), ("fr", "android")]),
        ]
        var best: [DownloadLink]?
        var lastErr: String?
        for (idx, q) in attempts.enumerated() {
            do {
                let res = try await request(
                    method: "POST",
                    url: apiBase + "/1/clouddrive/file/download",
                    query: q,
                    body: ["fids": fids]
                )
                _ = try check(res, what: "获取直链")
                let parsed = parseDownloadData(PanJson.get(res, "data"))
                if isUsable(parsed) {
                    if best == nil || totalScore(parsed) > totalScore(best!) {
                        best = parsed
                    }
                    if idx == 0 && avgScore(parsed) >= Double(Self.fastPathScore) && freshEnough(parsed) {
                        return parsed
                    }
                }
            } catch {
                lastErr = error.localizedDescription
            }
        }
        if let best { return best }
        throw PanApiError(lastErr ?? "获取直链失败")
    }

    public func ensureFolder(path: String) async throws -> String {
        if let existing = try? await pathFid(path), !existing.isEmpty {
            return existing
        }
        return try await mkdir(path)
    }

    public func pathFid(_ path: String) async throws -> String? {
        let res = try await request(
            method: "POST",
            url: apiBase + "/1/clouddrive/file/info/path_list",
            query: ["pr": pr, "fr": "pc"],
            body: ["file_path": [path], "namespace": "0"]
        )
        _ = try check(res, what: "查询目录")
        let arr = PanJson.asArray(PanJson.get(res, "data")) ?? []
        for it in arr {
            if PanJson.asString(PanJson.get(it, "file_path")) == path {
                return PanJson.asString(PanJson.get(it, "fid"))
            }
        }
        return nil
    }

    public func mkdir(_ path: String) async throws -> String {
        let res = try await request(
            method: "POST",
            url: apiBase + "/1/clouddrive/file",
            query: ["pr": pr, "fr": "pc", "uc_param_str": ""],
            body: ["pdir_fid": "0", "file_name": "", "dir_path": path, "dir_init_lock": false]
        )
        _ = try check(res, what: "创建文件夹")
        guard let fid = PanJson.asString(PanJson.getPath(res, "data", "fid")), !fid.isEmpty else {
            throw PanApiError("创建文件夹失败: 未返回目录ID")
        }
        return fid
    }

    public func saveShareAndGetFids(
        fidList: [String],
        tokenList: [String],
        toPdirFid: String,
        pwdId: String,
        stoken: String
    ) async throws -> [String] {
        let dt = Int.random(in: 60000...300000)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let query: [String: String] = [
            "pr": pr, "fr": "pc", "uc_param_str": "", "app": "clouddrive",
            "__dt": "\(dt)", "__t": "\(nowMs)",
        ]
        let body: [String: Any] = [
            "fid_list": fidList,
            "fid_token_list": tokenList,
            "to_pdir_fid": toPdirFid,
            "pwd_id": pwdId,
            "stoken": stoken,
            "pdir_fid": "0",
            "scene": "link",
        ]
        let res = try await request(method: "POST", url: apiBase + "/1/clouddrive/share/sharepage/save", query: query, body: body)
        _ = try check(res, what: "转存")
        guard let taskId = PanJson.asString(PanJson.getPath(res, "data", "task_id")), !taskId.isEmpty else {
            throw PanApiError("转存接口未返回任务ID")
        }

        let backoffMs: [UInt64] = [0, 150, 250, 400, 600, 900]
        let deadline = Date().addingTimeInterval(300)
        var retry = 0
        while Date() < deadline {
            try Task.checkCancellation()
            let tQuery: [String: String] = [
                "pr": pr, "fr": "pc", "uc_param_str": "",
                "task_id": taskId, "retry_index": "\(retry)",
                "__dt": "\(Int.random(in: 60000...300000))",
                "__t": "\(Int64(Date().timeIntervalSince1970 * 1000))",
            ]
            let taskRes = try await request(method: "GET", url: apiBase + "/1/clouddrive/task", query: tQuery)
            _ = try check(taskRes, what: "查询转存任务")
            let data = PanJson.get(taskRes, "data")
            let status = PanJson.asInt64(PanJson.get(data, "status"))
            if status == 2 {
                let arr = PanJson.asArray(PanJson.getPath(data, "save_as", "save_as_top_fids")) ?? []
                return arr.compactMap { PanJson.asString($0) }.filter { !$0.isEmpty }
            }
            let failedCode = PanJson.asInt64(PanJson.get(data, "failed_code"))
            if failedCode != 0 || status < 0 {
                let msg = PanJson.asString(PanJson.get(data, "message")) ?? ""
                if failedCode == 32003 || failedCode == 23017 || failedCode == 23018 || isCapacityMessage(msg) {
                    throw PanApiError("网盘容量不足，无法完成转存（请清理网盘空间或减少选择文件）", code: "\(failedCode)")
                }
                throw PanApiError("转存任务失败（code=\(failedCode), status=\(status)）", code: "\(failedCode)")
            }
            retry += 1
            let wait = retry < backoffMs.count ? backoffMs[retry] : 1500
            try await Task.sleep(nanoseconds: wait * 1_000_000)
        }
        throw PanApiError("转存任务超时")
    }

    public func deleteFiles(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let res = try await request(
            method: "POST",
            url: apiBase + "/1/clouddrive/file/delete",
            query: ["pr": pr, "fr": "pc", "uc_param_str": ""],
            body: ["action_type": 2, "filelist": ids, "exclude_fids": [String]()]
        )
        _ = try check(res, what: "删除文件")
    }

    public func cleanupStored(ids: [String]) async {
        guard !ids.isEmpty else { return }
        do {
            try await deleteFiles(ids: ids)
            try? await purgeRecycle(fids: ids)
        } catch {
            setLastError("清理转存副本失败：\(error.localizedDescription)")
        }
    }

    /// Cleans all files/folders inside the `/GeZi` transit folder and purges them from recycle bin.
    public func cleanupTransferFolder() async throws -> Int {
        guard isLoggedIn else { return 0 }
        guard let folderFid = try await pathFid("/" + QuarkConstants.defaultFolder), !folderFid.isEmpty else {
            return 0
        }
        let entries = try await listOwnDir(parentId: folderFid)
        let fids = entries.map(\.fid).filter { !$0.isEmpty }
        guard !fids.isEmpty else { return 0 }
        try await deleteFiles(ids: fids)
        try? await purgeRecycle(fids: fids)
        return fids.count
    }

    /// Removes legacy root-level temporary folders prefixed with `GeZi临时转存_`.
    public func purgeLegacyTempFolders() async -> Int {
        guard isLoggedIn else { return 0 }
        do {
            let rootEntries = try await listOwnDir(parentId: "0")
            let legacyFids = rootEntries
                .filter { $0.isDir && $0.name.hasPrefix(PanTempFolderConstants.legacyPrefix) && !$0.fid.isEmpty }
                .map(\.fid)
            guard !legacyFids.isEmpty else { return 0 }
            try await deleteFiles(ids: legacyFids)
            try? await purgeRecycle(fids: legacyFids)
            return legacyFids.count
        } catch {
            return 0
        }
    }

    public func purgeRecycle(fids: [String]) async throws {
        let fidSet = Set(fids)
        var records: [String] = []
        for page in 1...10 {
            let res = try await request(
                method: "GET",
                url: apiBase + "/1/clouddrive/file/recycle/list",
                query: ["_page": "\(page)", "_size": "50", "pr": pr, "fr": "pc", "uc_param_str": ""]
            )
            _ = try check(res, what: "读取回收站")
            let list = PanJson.asArray(PanJson.getPath(res, "data", "list")) ?? []
            for it in list {
                let fid = PanJson.asString(PanJson.get(it, "fid")) ?? ""
                if fidSet.contains(fid), let rid = PanJson.asString(PanJson.get(it, "record_id")), !rid.isEmpty {
                    records.append(rid)
                }
            }
            if list.count < 50 { break }
        }
        if !records.isEmpty {
            let res = try await request(
                method: "POST",
                url: apiBase + "/1/clouddrive/file/recycle/remove",
                query: ["uc_param_str": "", "fr": "pc", "pr": pr],
                body: ["select_mode": 2, "record_list": records]
            )
            _ = try check(res, what: "清理回收站")
        }
    }

    // MARK: - Single-flight __puus renewal

    public func refreshPuus() async -> Bool {
        let existingTask: Task<Bool, Never>? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return refreshingPuus
        }()
        if let existingTask {
            return await existingTask.value
        }

        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            defer {
                self.stateLock.withLock {
                    self.refreshingPuus = nil
                }
            }
            return await self.refreshPuusCore()
        }

        stateLock.withLock {
            refreshingPuus = task
        }
        return await task.value
    }

    private func refreshPuusCore() async -> Bool {
        stateLock.withLock {
            lastPuusRefreshAt = Date()
        }

        let current = cookieString
        guard !current.isEmpty,
              let pus = CookieText.value(named: QuarkConstants.cookiePus, in: current),
              !pus.isEmpty else {
            return false
        }
        let stripped = CookieText.strip(named: QuarkConstants.loginCookieKey, from: current)
        guard !stripped.isEmpty, let url = URL(string: configUrl) else { return false }

        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "GET"
        var hdrs = buildHeaders(useWebUa: false)
        hdrs["Cookie"] = stripped
        for (k, v) in hdrs { req.setValue(v, forHTTPHeaderField: k) }

        do {
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            let setCookies = ResponseCookieExtractor.extract(from: http, url: url)
            var freshPuus: String?
            for (k, v) in setCookies where !k.isEmpty && !v.isEmpty {
                if k.lowercased() == QuarkConstants.loginCookieKey {
                    freshPuus = v
                } else if k.lowercased() == QuarkConstants.cookiePus {
                    setCookie(name: QuarkConstants.cookiePus, value: v)
                }
            }
            guard let freshPuus, !freshPuus.isEmpty else { return false }
            setCookie(name: QuarkConstants.loginCookieKey, value: freshPuus)
            let updated = cookieString
            if updated != current {
                notifyCookieChanged(oldCookie: current, newCookie: updated)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - HTTP Core

    private func buildHeaders(useWebUa: Bool) -> [String: String] {
        let profile = PanClientProfile.for(kind)
        var hdrs: [String: String] = [
            "User-Agent": useWebUa ? UcConstants.webUa : profile.apiUserAgent,
            "Referer": profile.referer,
            "Origin": profile.origin,
        ]
        profile.applyHeaders(to: &hdrs)
        let ck = cookieString
        if !ck.isEmpty {
            hdrs["Cookie"] = ck
        }
        return hdrs
    }

    private func request(
        method: String,
        url: String,
        query: [String: String]? = nil,
        body: Any? = nil,
        useWebUa: Bool = false
    ) async throws -> Any? {
        var authRetry = 0
        while true {
            do {
                return try await requestCore(method: method, url: url, query: query, body: body, useWebUa: useWebUa)
            } catch let err as PanApiError where (err.httpStatus == 401 || err.httpStatus == 412) && authRetry < 1 {
                authRetry += 1
                try await Task.sleep(nanoseconds: UInt64.random(in: 2_000_000_000...3_500_000_000))
                let renewed = await refreshPuus()
                if !renewed {
                    throw PanApiError(
                        err.httpStatus == 401 ? "登录态已失效(401)，请重新登录" : "请求被拦截(412)，请重新登录",
                        code: err.code,
                        httpStatus: err.httpStatus
                    )
                }
                continue
            }
        }
    }

    private func requestCore(
        method: String,
        url: String,
        query: [String: String]?,
        body: Any?,
        useWebUa: Bool
    ) async throws -> Any? {
        let fullStr = NetworkProxyOptions.buildURL(base: url, query: query)
        guard let fullUrl = URL(string: fullStr) else {
            throw PanApiError("无效请求地址")
        }

        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            var req = URLRequest(url: fullUrl, timeoutInterval: 30)
            req.httpMethod = method
            let hdrs = buildHeaders(useWebUa: useWebUa)
            for (k, v) in hdrs { req.setValue(v, forHTTPHeaderField: k) }
            if let body {
                req.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
                req.httpBody = PanJson.serializeData(body)
            }

            let (data, resp): (Data, URLResponse)
            do {
                (data, resp) = try await session.data(for: req)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt < maxAttempts {
                    try await Task.sleep(nanoseconds: UInt64(500 * attempt) * 1_000_000)
                    continue
                }
                throw PanApiError("网络请求失败 (\(Self.safeUrlPath(fullStr))): \(error.localizedDescription)")
            }

            guard let http = resp as? HTTPURLResponse else {
                throw PanApiError("无效 HTTP 响应 (\(Self.safeUrlPath(fullStr)))")
            }

            // Merge non-empty Set-Cookies only (UC sends empty cookies on auth errors!)
            let extracted = ResponseCookieExtractor.extract(from: http, url: fullUrl)
            if !extracted.isEmpty {
                let (oldCk, newCk, changed) = mergeSetCookies(extracted)
                if changed {
                    notifyCookieChanged(oldCookie: oldCk, newCookie: newCk)
                }
            }

            let status = http.statusCode
            if (status == 429 || status == 408 || status >= 500) && attempt < maxAttempts {
                try await Task.sleep(nanoseconds: UInt64(1000 * (1 << (attempt - 1))) * 1_000_000)
                continue
            }

            let text = String(data: data, encoding: .utf8) ?? ""
            if let obj = PanJson.deserialize(text) {
                if status == 401 || status == 412 {
                    throw PanApiError(authHint(status) ?? "HTTP \(status)", httpStatus: status)
                }
                return obj
            }

            if let hint = authHint(status) {
                throw PanApiError(hint, httpStatus: status)
            }
            if PanJson.looksLikeHtml(text) {
                throw PanApiError("\(displayName)登录态无效或已过期（返回了登录页而非数据），请重新登录。", httpStatus: status)
            }
            throw PanApiError("HTTP \(status): \(PanJson.truncate(text, max: 200))", httpStatus: status)
        }
        throw PanApiError("请求失败")
    }

    private func authHint(_ code: Int) -> String? {
        switch code {
        case 401: return "登录态已失效(401)，请重新登录"
        case 403: return "访问被拒绝(403)，可能是登录态失效或权限不足"
        case 412: return "请求被拦截(412)，请稍后重试；若持续出现请重新登录"
        case 429: return "请求过于频繁(429)，已自动退避，请稍后再试"
        default: return nil
        }
    }

    private func check(_ res: Any?, what: String) throws -> Any {
        guard let dict = PanJson.asDict(res) else {
            throw PanApiError("[\(what)] 接口返回异常")
        }
        let status = PanJson.asInt64(dict["status"])
        let code = PanJson.asInt64(dict["code"])
        if (status == 200 || status == 0) && code == 0 {
            return dict
        }
        let msg = PanJson.asString(dict["message"]) ?? PanJson.asString(dict["msg"]) ?? PanJson.truncate(PanJson.serialize(dict), max: 200)
        if code == 41008
            || msg.contains("提取码")
            || ShareProbeClassifier.looksPasscodeWrong(msg)
            || ShareProbeClassifier.looksPasscodeRequired(msg) {
            let isWrong = ShareProbeClassifier.looksPasscodeWrong(msg)
            let errMsg = msg.isEmpty ? (isWrong ? "提取码错误" : "该分享需要提取码") : msg
            throw PasscodeRequiredError(errMsg, isWrongPasscode: isWrong)
        }
        if msg.contains("user NOT real name") {
            throw PanApiError("账号未实名无法分享，请前往官方进行实名", code: "\(code)")
        }
        if Self.isCapacityMessage(msg) || code == 23017 || code == 23018 || code == 32003 {
            throw PanApiError("网盘容量不足，无法完成转存（请清理网盘空间或减少选择文件）", code: "\(code)")
        }
        throw PanApiError("[\(what)] \(msg)", code: "\(code)")
    }

    /// Detects storage-capacity / quota-exceeded messages across Quark/UC endpoints.
    public static func isCapacityMessage(_ msg: String) -> Bool {
        guard !msg.isEmpty else { return false }
        let m = msg.lowercased()
        return msg.contains("容量") || msg.contains("空间不足") || msg.contains("空间已满")
            || msg.contains("超出容量") || msg.contains("超出空间")
            || m.contains("exceeded") || m.contains("capacity") || m.contains("storage full")
            || m.contains("storage is full") || m.contains("not enough space")
            || m.contains("space limit") || m.contains("no space")
            || m.contains("insufficient storage") || m.contains("insufficient space")
            || m.contains("insufficient quota") || m.contains("insufficient capacity")
            || m.contains("quota") || m.contains("disk full")
    }

    /// Strips query strings and fragments from a URL before including it in errors/logs so `stoken`/`pwd_id` never leak.
    public static func safeUrlPath(_ url: String) -> String {
        guard !url.isEmpty else { return "" }
        var end = url.endIndex
        if let q = url.firstIndex(of: "?") {
            end = min(end, q)
        }
        if let h = url.firstIndex(of: "#") {
            end = min(end, h)
        }
        return String(url[..<end])
    }

    private func isCapacityMessage(_ msg: String) -> Bool {
        Self.isCapacityMessage(msg)
    }

    private func mergeSetCookies(_ pairs: [(String, String)]) -> (old: String, new: String, changed: Bool) {
        stateLock.withLock {
            let oldStr = CookieText.join(cookies)
            var mutated = false
            for (k, v) in pairs where !k.isEmpty && !v.isEmpty {
                if cookies[k] != v {
                    cookies[k] = v
                    mutated = true
                }
            }
            if !mutated {
                return (oldStr, oldStr, false)
            }
            let newStr = CookieText.join(cookies)
            return (oldStr, newStr, oldStr != newStr)
        }
    }

    private func notifyCookieChanged(oldCookie: String, newCookie: String) {
        onCookieChanged?(newCookie)
        if let sink = Self.cookieRotatedSink {
            sink(kind, oldCookie, newCookie)
        }
    }

    private func setLoginState(_ state: PanLoginState) {
        stateLock.withLock { _loginState = state }
    }

    private func setLastError(_ msg: String) {
        stateLock.lock()
        _lastError = msg
        stateLock.unlock()
    }

    private func pickPositive(_ obj: Any?, keys: [String]) -> Int64 {
        for k in keys {
            let v = PanJson.asInt64(PanJson.get(obj, k))
            if v > 0 { return v }
        }
        return 0
    }

    private func normalizeEntry(_ it: Any, share: Bool) -> PanFileEntry {
        PanFileEntry(
            fid: PanJson.asString(PanJson.get(it, "fid")) ?? PanJson.asString(PanJson.get(it, "file_id")) ?? "",
            name: PanJson.asString(PanJson.get(it, "file_name")) ?? PanJson.asString(PanJson.get(it, "name")) ?? "",
            size: PanJson.asInt64(PanJson.get(it, "size")),
            isDir: PanJson.asBool(PanJson.get(it, "dir")) || PanJson.asBool(PanJson.get(it, "is_dir")) || PanJson.asInt64(PanJson.get(it, "file_type")) == 0,
            token: share ? (PanJson.asString(PanJson.get(it, "share_fid_token")) ?? PanJson.asString(PanJson.get(it, "fid_token")) ?? "") : "",
            md5: PanJson.asString(PanJson.get(it, "md5")) ?? PanJson.asString(PanJson.get(it, "file_md5")),
            sha1: PanJson.asString(PanJson.get(it, "sha1")) ?? PanJson.asString(PanJson.get(it, "file_sha1")),
            sha256: PanJson.asString(PanJson.get(it, "sha256")) ?? PanJson.asString(PanJson.get(it, "file_sha256"))
        )
    }

    private func parseDownloadData(_ data: Any?) -> [DownloadLink] {
        if let arr = PanJson.asArray(data) {
            return arr.map(normalizeDownload)
        }
        if let list = PanJson.asArray(PanJson.get(data, "list")) {
            return list.map(normalizeDownload)
        }
        if let files = PanJson.asArray(PanJson.get(data, "files")) {
            return files.map(normalizeDownload)
        }
        if let d = PanJson.asDict(data) {
            return [normalizeDownload(d)]
        }
        return []
    }

    private func normalizeDownload(_ it: Any) -> DownloadLink {
        let url = PanJson.asString(PanJson.get(it, "download_url")) ?? ""
        return DownloadLink(
            fid: PanJson.asString(PanJson.get(it, "fid")) ?? "",
            downloadUrl: url,
            name: PanJson.asString(PanJson.get(it, "file_name")) ?? "",
            size: PanJson.asInt64(PanJson.get(it, "size")),
            md5: PanJson.asString(PanJson.get(it, "md5")) ?? PanJson.asString(PanJson.get(it, "file_md5")),
            sha1: PanJson.asString(PanJson.get(it, "sha1")) ?? PanJson.asString(PanJson.get(it, "file_sha1")),
            sha256: PanJson.asString(PanJson.get(it, "sha256")) ?? PanJson.asString(PanJson.get(it, "file_sha256")),
            urlExpiresUnix: LinkQuality.expiresUnix(url)
        )
    }

    private func freshEnough(_ links: [DownloadLink], nowUnix: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        guard !links.isEmpty else { return false }
        for link in links {
            let exp = link.urlExpiresUnix > 0 ? link.urlExpiresUnix : LinkQuality.expiresUnix(link.downloadUrl)
            if exp > 0 && (exp - nowUnix) < LinkQuality.shortLifetimeSeconds {
                return false
            }
        }
        return true
    }

    private func isUsable(_ links: [DownloadLink]) -> Bool {
        links.contains { $0.downloadUrl.count > 20 }
    }

    private func totalScore(_ links: [DownloadLink]) -> Int {
        links.reduce(0) { $0 + max(0, LinkQuality.score($1.downloadUrl)) }
    }

    private func avgScore(_ links: [DownloadLink]) -> Double {
        guard !links.isEmpty else { return -1 }
        return Double(totalScore(links)) / Double(links.count)
    }
}
