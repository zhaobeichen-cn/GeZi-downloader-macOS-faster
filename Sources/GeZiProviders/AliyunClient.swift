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
import CryptoKit
import Security
import GeZiCore

/// Aliyun Drive endpoints & signing constants.
public enum AliyunConstants {
    public static let authBase = "https://auth.aliyundrive.com"
    public static let openAuthBase = "https://open.aliyundrive.com"
    public static let webClientId = "abe7fc1e4df241678bf7d422e0d930da"
    public static let apiBase = "https://api.aliyundrive.com"
    public static let userBase = "https://user.aliyundrive.com"

    public static let referer = "https://www.aliyundrive.com/"
    public static let origin = "https://www.aliyundrive.com"
    public static let downloadReferer = "https://www.alipan.com/"

    public static let apiUa =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    public static let pageSize = 100
    public static let ownPageSize = 200
    public static let shareTokenHeader = "x-share-token"
    public static let downloadUrlExpireSec = 14400

    public static let deviceSessionPath = "/users/v1/users/device/create_session"
    public static let ownFileListPath = "/adrive/v3/file/list"
    public static let spaceInfoPath = "/v2/databox/get_personal_info"
    public static let fileCopyPath = "/file/copy"
    public static let fileCreatePath = "/adrive/v2/file/createWithFolders"
    public static let transitFolderName = "GeZi"
    public static let batchPath = "/adrive/v4/batch"
    public static let asyncTaskGetPath = "/v2/async_task/get"
    public static let ownDownloadUrlPath = "/v2/file/get_download_url"
    public static let openApiDownloadUrl = "https://openapi.alipan.com/adrive/v1.0/openFile/getDownloadUrl"
    public static let recyclebinTrashPath = "/v2/recyclebin/trash"
    public static let driveMigratePath = "/v2/user/driveMigrate"

    public static let canary = "client=web,app=adrive,version=v6.8.12"
    public static let deviceName = "GeZi-macOS"
    public static let deviceModel = "macOS网页版"
    public static let deviceSessionMinutes = 25
}

/// Process-wide coordinator serializing concurrent Aliyun `refresh_token` exchanges keyed by SHA-256
/// of the old refresh token, with a short-lived result cache so concurrent instances never race and
/// invalidate a single-use `refresh_token`.
public actor AliyunRefreshCoordinator {
    public struct RefreshResult: Sendable {
        public let accessToken: String
        public let refreshToken: String
        public let driveId: String
        public let expiresAt: Date

        public init(accessToken: String, refreshToken: String, driveId: String, expiresAt: Date) {
            self.accessToken = accessToken
            self.refreshToken = refreshToken
            self.driveId = driveId
            self.expiresAt = expiresAt
        }
    }

    public static let shared = AliyunRefreshCoordinator()

    private var cache: [String: RefreshResult] = [:]
    private var inFlight: [String: Task<RefreshResult, Error>] = [:]

    public static func tokenKey(_ refreshToken: String, authBase: String = AliyunConstants.authBase) -> String {
        let normalizedBase = authBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let digest = SHA256.hash(data: Data("\(normalizedBase)|\(refreshToken)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func resetCache() {
        cache.removeAll()
    }

    public func refresh(
        oldRefreshToken: String,
        authBase: String,
        operation: @escaping @Sendable () async throws -> RefreshResult
    ) async throws -> RefreshResult {
        let now = Date()
        prune(now: now)

        let key = Self.tokenKey(oldRefreshToken, authBase: authBase)
        if let hit = cache[key], now < hit.expiresAt {
            return hit
        }
        if let running = inFlight[key] {
            return try await running.value
        }

        let task = Task<RefreshResult, Error> {
            try await operation()
        }
        inFlight[key] = task

        do {
            let result = try await task.value
            inFlight.removeValue(forKey: key)
            cache[key] = result
            return result
        } catch {
            inFlight.removeValue(forKey: key)
            throw error
        }
    }

    private func prune(now: Date) {
        guard !cache.isEmpty else { return }
        cache = cache.filter { $0.value.expiresAt > now }
    }
}

/// Aliyun Drive provider with single-flight OAuth refresh_token rotation,
/// secp256k1 device session signing, resource/backup drive migration,
/// share listing, batch v4 transfer + delayed cleanup, and 3-tier direct link fallback.
public final class AliyunClient: PanProvider, PanLegacyTempCleaner {
    private let session: URLSession
    private let apiBase: String
    private let authBase: String
    private let openAuthBase: String
    private let userBase: String

    private let lock = NSLock()
    private var _refreshToken: String
    private var _webAccessToken: String
    private var _accessToken: String = ""
    private var _accessTokenExpiresAt: Date = .distantPast
    private var _driveId: String = ""
    private var _resourceDriveId: String = ""
    private var _domainId: String = ""
    private var _accountName: String = ""
    private var _avatarUrl: String = ""
    private var _userId: String = ""
    private var _deviceId: String
    private var _devicePrivateKey: String
    private var _deviceSignature: String = ""
    private var _deviceSessionExpiresAt: Date = .distantPast
    private var _lastError: String = ""
    private var _lastSaveError: String = ""
    private var _loginState: PanLoginState = .unknown
    private var _rootFolderCacheName: String = ""
    private var _rootFolderCacheId: String = ""
    private var shareTokens: [String: String] = [:]

    public var onTokenRotated: ((String, String, String) -> Void)?

    private static let callbackLock = NSLock()
    private static var _tokenRenewed: (@Sendable (String, String) -> Void)?
    private static var _deviceIdentityCreated: (@Sendable (String, String) -> Void)?

    /// Process-wide callback invoked `(oldRefreshToken, newRefreshToken)` when a refresh token rotates.
    public static var tokenRenewed: (@Sendable (String, String) -> Void)? {
        get { callbackLock.withLock { _tokenRenewed } }
        set { callbackLock.withLock { _tokenRenewed = newValue } }
    }

    /// Process-wide callback invoked `(deviceId, privateKey)` when a new secp256k1 device identity is generated.
    public static var deviceIdentityCreated: (@Sendable (String, String) -> Void)? {
        get { callbackLock.withLock { _deviceIdentityCreated } }
        set { callbackLock.withLock { _deviceIdentityCreated = newValue } }
    }

    public init(
        refreshToken: String = "",
        accessToken: String = "",
        deviceId: String = "",
        devicePrivateKey: String = "",
        apiBase: String? = nil,
        authBase: String? = nil,
        openAuthBase: String? = nil,
        userBase: String? = nil
    ) {
        self._refreshToken = refreshToken
        self._webAccessToken = accessToken
        self._deviceId = deviceId
        self._devicePrivateKey = devicePrivateKey
        if !accessToken.isEmpty {
            self._accessToken = accessToken
            self._accessTokenExpiresAt = Date().addingTimeInterval(90 * 60)
        }
        self.apiBase = (apiBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) ?? AliyunConstants.apiBase
        self.authBase = (authBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) ?? AliyunConstants.authBase
        self.openAuthBase = (openAuthBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            ?? (authBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            ?? AliyunConstants.openAuthBase
        self.userBase = (userBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            ?? (apiBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            ?? AliyunConstants.userBase

        let cfg = NetworkProxyOptions.makeSessionConfiguration(timeout: 60, maxConnectionsPerHost: 32, acceptCookies: false)
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public var kind: PanKind { .aliyun }
    public var displayName: String { "阿里云盘" }

    public var capabilities: PanCapabilities {
        PanCapabilities(
            transferFree: false,
            needsCaptcha: false,
            needsSignature: true,
            supportsPasscode: true,
            supportsSubFolder: true,
            requiresLogin: true,
            note: "支持内嵌登录与自动续期；分享文件自动转存至 GeZi 目录并在下载结束后清理。"
        )
    }

    public var isLoggedIn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !_refreshToken.isEmpty || !_webAccessToken.isEmpty
    }

    public var accountName: String { lock.withLock { _accountName } }
    public var accountId: String { userId }
    public var domainId: String { lock.withLock { _domainId } }
    public var loginState: PanLoginState { lock.withLock { _loginState } }
    public var avatarUrl: String { lock.withLock { _avatarUrl } }
    public var lastError: String { lock.withLock { _lastError } }
    public var lastSaveError: String { lock.withLock { _lastSaveError } }
    public var refreshToken: String { lock.withLock { _refreshToken } }
    public var accessToken: String { lock.withLock { _accessToken } }
    public var deviceId: String { lock.withLock { _deviceId } }
    public var devicePrivateKey: String { lock.withLock { _devicePrivateKey } }
    public var userId: String { lock.withLock { _userId } }
    public var isShortLivedOnly: Bool {
        lock.withLock { _refreshToken.isEmpty && !_webAccessToken.isEmpty }
    }

    private func invalidateRootFolderCache() {
        lock.withLock {
            _rootFolderCacheName = ""
            _rootFolderCacheId = ""
        }
    }

    private var ownDriveId: String {
        lock.withLock { !_resourceDriveId.isEmpty ? _resourceDriveId : _driveId }
    }

    private func requireOwnDriveId() throws -> String {
        let id = ownDriveId
        guard !id.isEmpty else {
            throw PanApiError("阿里云盘没有取到盘 id（资源盘和备份盘都为空），请重新验证登录态。")
        }
        return id
    }

    // MARK: - Single-flight OAuth Token Refresh

    /// Attempts pure-HTTP renewal via `refresh_token` without opening a WebView or registering a new web device.
    public func trySilentRefresh() async -> Bool {
        let rt = lock.withLock { _refreshToken }
        guard !rt.isEmpty else { return false }
        do {
            try await ensureAccessToken()
            return !accessToken.isEmpty
        } catch is CancellationError {
            return false
        } catch {
            return false
        }
    }

    public func ensureAccessToken() async throws {
        let valid: Bool = lock.withLock {
            !_accessToken.isEmpty && Date() < _accessTokenExpiresAt
        }
        if valid { return }

        let (rt, webAt) = lock.withLock { (_refreshToken, _webAccessToken) }
        if rt.isEmpty {
            if !webAt.isEmpty {
                throw PanApiError("阿里云盘登录已过期：网页只提供了短期令牌（无 refresh_token），请重新登录。", code: "LOGIN_EXPIRED", httpStatus: 401)
            }
            throw PanApiError("阿里云盘未登录：缺少 refresh_token。", code: "LOGIN_REQUIRED", httpStatus: 401)
        }

        let outcome = try await AliyunRefreshCoordinator.shared.refresh(
            oldRefreshToken: rt,
            authBase: authBase
        ) { [self] in
            try await self.executeTokenRefreshRequest(oldRefreshToken: rt)
        }

        let (finalRt, finalDev, finalKey, rotatedChanged): (String, String, String, Bool) = lock.withLock {
            _accessToken = outcome.accessToken
            let changed = !outcome.refreshToken.isEmpty && outcome.refreshToken != rt
            if !outcome.refreshToken.isEmpty { _refreshToken = outcome.refreshToken }
            if !outcome.driveId.isEmpty { _driveId = outcome.driveId }
            _accessTokenExpiresAt = outcome.expiresAt
            return (_refreshToken, _deviceId, _devicePrivateKey, changed)
        }
        if rotatedChanged {
            onTokenRotated?(finalRt, finalDev, finalKey)
            Self.tokenRenewed?(rt, finalRt)
        }
    }

    private func executeTokenRefreshRequest(oldRefreshToken rt: String) async throws -> AliyunRefreshCoordinator.RefreshResult {
        var res: Any? = nil
        var lastErr: String? = nil
        var lastCode: String? = nil
        var lastStatus: Int? = nil

        // 1) New web OAuth endpoint
        do {
            let body: [String: Any] = [
                "client_id": AliyunConstants.webClientId,
                "grant_type": "refresh_token",
                "refresh_token": rt,
            ]
            let r = try await postJson(url: openAuthBase + "/oauth/access_token", body: body, allowTokenRefresh: false)
            if let at = PanJson.asString(PanJson.get(r, "access_token")), !at.isEmpty {
                res = r
            }
        } catch let apiErr as PanApiError {
            lastErr = apiErr.message
            lastCode = apiErr.code
            lastStatus = apiErr.httpStatus
        } catch {
            lastErr = error.localizedDescription
        }

        // 2) Legacy auth endpoint fallback
        if res == nil {
            do {
                let body: [String: Any] = [
                    "refresh_token": rt,
                    "grant_type": "refresh_token",
                ]
                let r = try await postJson(url: authBase + "/v2/account/token", body: body, allowTokenRefresh: false)
                if let at = PanJson.asString(PanJson.get(r, "access_token")), !at.isEmpty {
                    res = r
                }
            } catch let apiErr as PanApiError {
                lastErr = apiErr.message
                lastCode = apiErr.code ?? lastCode
                lastStatus = apiErr.httpStatus ?? lastStatus
            } catch {
                lastErr = error.localizedDescription
            }
        }

        guard let res, let newAccess = PanJson.asString(PanJson.get(res, "access_token")), !newAccess.isEmpty else {
            let msg = lastErr ?? "换 token 请求失败"
            let errCode = PanJson.asString(PanJson.get(res, "code"))
                ?? PanJson.asString(PanJson.get(res, "error"))
                ?? lastCode
            throw PanApiError("阿里云盘刷新登录态失败：\(msg)（refresh_token 可能已过期，需重新登录）。", code: errCode, httpStatus: lastStatus)
        }

        let rotated = PanJson.asString(PanJson.get(res, "refresh_token")) ?? ""
        let driveId = PanJson.asString(PanJson.get(res, "default_drive_id")) ?? ""
        let expiresIn = PanJson.asInt64(PanJson.get(res, "expires_in"))
        let exp = expiresIn > 300 ? Date().addingTimeInterval(TimeInterval(expiresIn - 300)) : Date().addingTimeInterval(60)
        return AliyunRefreshCoordinator.RefreshResult(
            accessToken: newAccess,
            refreshToken: rotated.isEmpty ? rt : rotated,
            driveId: driveId,
            expiresAt: exp
        )
    }

    // MARK: - Device Session (secp256k1)

    public func ensureDeviceSession() async throws {
        let valid: Bool = lock.withLock {
            !_deviceSignature.isEmpty && Date() < _deviceSessionExpiresAt.addingTimeInterval(-60)
        }
        if valid { return }

        try await ensureAccessToken()

        var (privKey, devId, uid, at) = lock.withLock { (_devicePrivateKey, _deviceId, _userId, _accessToken) }
        var identityCreated = false
        if privKey.isEmpty {
            privKey = AliyunSignature.newPrivateKeyHex()
            identityCreated = true
        }
        if devId.isEmpty {
            devId = Self.newHexId()
            identityCreated = true
        }
        lock.withLock {
            _devicePrivateKey = privKey
            _deviceId = devId
        }
        if identityCreated {
            Self.deviceIdentityCreated?(devId, privKey)
        }

        if uid.isEmpty {
            let me = try await postJson(url: apiBase + "/v2/user/get", body: [:], accessToken: at)
            uid = PanJson.asString(PanJson.get(me, "user_id")) ?? ""
            guard !uid.isEmpty else {
                throw PanApiError("阿里云盘未返回账号标识（user_id），无法建立设备会话。")
            }
            let did = PanJson.asString(PanJson.get(me, "default_drive_id")) ?? ""
            let dom = PanJson.asString(PanJson.get(me, "domain_id")) ?? ""
            lock.withLock {
                _userId = uid
                if !did.isEmpty { _driveId = did }
                if !dom.isEmpty { _domainId = dom }
            }
        }

        let signed = try AliyunSignature.sign(privateKeyHex: privKey, deviceId: devId, userId: uid, nonce: 0)
        let body: [String: Any] = [
            "deviceName": AliyunConstants.deviceName,
            "modelName": AliyunConstants.deviceModel,
            "pubKey": signed.publicKey,
        ]
        at = lock.withLock { _accessToken }
        let res = try await postJson(
            url: apiBase + AliyunConstants.deviceSessionPath,
            body: body,
            accessToken: at,
            deviceId: devId,
            signature: signed.signature
        )
        guard PanJson.asBool(PanJson.get(res, "result")) else {
            let msg = PanJson.asString(PanJson.get(res, "message")) ?? "服务端未返回 result=true"
            let code = PanJson.asString(PanJson.get(res, "code")) ?? ""
            if Self.isDeviceLimitError(code: code, message: msg) {
                throw PanApiError(Self.deviceLimitUserMessage, code: code)
            }
            throw PanApiError("阿里云盘设备会话创建失败：\(msg)", code: code.isEmpty ? nil : code)
        }

        let finalRt = lock.withLock { () -> String in
            _deviceSignature = signed.signature
            _deviceSessionExpiresAt = Date().addingTimeInterval(TimeInterval(AliyunConstants.deviceSessionMinutes * 60))
            return _refreshToken
        }
        onTokenRotated?(finalRt, devId, privKey)
    }

    // MARK: - Validate & Account

    public func validate() async -> (ok: Bool, nick: String) {
        lock.withLock { _loginState = .unknown }
        do {
            try await ensureAccessToken()
            let at = lock.withLock { _accessToken }
            let res = try await postJson(url: apiBase + "/v2/user/get", body: [:], accessToken: at)
            let nick = PanJson.asString(PanJson.get(res, "nick_name")) ?? PanJson.asString(PanJson.get(res, "name")) ?? ""
            let avatar = PanJson.asString(PanJson.get(res, "avatar"))
                ?? PanJson.asString(PanJson.get(res, "avatar_url"))
                ?? PanJson.asString(PanJson.get(res, "avatarUrl"))
                ?? PanJson.asString(PanJson.get(res, "icon")) ?? ""
            let uid = PanJson.asString(PanJson.get(res, "user_id")) ?? ""
            let did = PanJson.asString(PanJson.get(res, "default_drive_id")) ?? ""
            let dom = PanJson.asString(PanJson.get(res, "domain_id")) ?? ""
            var rid = PanJson.asString(PanJson.get(res, "resource_drive_id")) ?? ""

            if rid.isEmpty {
                if let mig = try? await postJson(url: userBase + AliyunConstants.driveMigratePath, body: [:], accessToken: at) {
                    rid = PanJson.asString(PanJson.get(mig, "resource_drive_id")) ?? ""
                    let bak = PanJson.asString(PanJson.get(mig, "backup_drive_id")) ?? ""
                    if !bak.isEmpty { lock.withLock { _driveId = bak } }
                }
            }

            lock.withLock {
                _accountName = nick.isEmpty ? "阿里云盘用户" : nick
                _avatarUrl = avatar
                if !uid.isEmpty { _userId = uid }
                if !did.isEmpty { _driveId = did }
                if !dom.isEmpty { _domainId = dom }
                if !rid.isEmpty { _resourceDriveId = rid }
                _lastError = ""
                _loginState = .valid
            }

            try? await ensureDeviceSession()
            return (true, accountName)
        } catch {
            let verdict = PanLoginClassifier.classify(error: error)
            lock.withLock {
                _lastError = error.localizedDescription
                _loginState = verdict.state
            }
            return (false, "")
        }
    }

    public func getSpace() async -> PanSpaceInfo {
        do {
            try await ensureDeviceSession()
            let (at, dev, sig) = lock.withLock { (_accessToken, _deviceId, _deviceSignature) }
            let res = try await postJson(
                url: apiBase + AliyunConstants.spaceInfoPath,
                body: [:],
                accessToken: at,
                deviceId: dev,
                signature: sig
            )
            let space = PanJson.get(res, "personal_space_info") ?? res
            return PanSpaceInfo(
                total: PanJson.asInt64(PanJson.get(space, "total_size")),
                used: PanJson.asInt64(PanJson.get(space, "used_size"))
            )
        } catch {
            lock.withLock { _lastError = "容量获取失败：\(error.localizedDescription)" }
            return PanSpaceInfo()
        }
    }

    // MARK: - Share API

    public func getShareToken(shareId: String, passcode: String) async throws -> String {
        guard !shareId.isEmpty else { throw PanApiError("阿里云盘分享 ID 为空。") }
        let cacheKey = "\(shareId)|\(passcode)"
        if let cached = lock.withLock({ shareTokens[cacheKey] }), !cached.isEmpty {
            return cached
        }
        let res: Any?
        do {
            res = try await postJson(
                url: apiBase + "/v2/share_link/get_share_token",
                body: ["share_id": shareId, "share_pwd": passcode]
            )
        } catch let err as PanApiError {
            let lowCode = (err.code ?? "").lowercased()
            let lowMsg = err.message.lowercased()
            if lowCode.contains("sharepwd") || lowCode.contains("password")
                || ShareProbeClassifier.looksPasscodeWrong(err.message)
                || ShareProbeClassifier.looksPasscodeRequired(err.message)
                || lowMsg.contains("share_pwd") || lowMsg.contains("password") || err.message.contains("密码") || err.message.contains("提取码") {
                let wrong = !passcode.isEmpty || ShareProbeClassifier.looksPasscodeWrong(err.message)
                throw PasscodeRequiredError(wrong ? "提取码不正确" : "该阿里云盘分享需要提取码", isWrongPasscode: wrong)
            }
            throw err
        }
        guard let token = PanJson.asString(PanJson.get(res, "share_token")), !token.isEmpty else {
            let msg = PanJson.asString(PanJson.get(res, "message")) ?? "未返回 share_token"
            let code = PanJson.asString(PanJson.get(res, "code")) ?? ""
            let lowCode = code.lowercased()
            let lowMsg = msg.lowercased()
            if lowCode.contains("sharepwd") || lowCode.contains("password")
                || lowMsg.contains("password") || msg.contains("密码") || msg.contains("提取码") {
                let wrong = !passcode.isEmpty || ShareProbeClassifier.looksPasscodeWrong(msg)
                throw PasscodeRequiredError(wrong ? "提取码不正确" : "该阿里云盘分享需要提取码", isWrongPasscode: wrong)
            }
            var hint = ""
            if lowCode.contains("notfound.sharelink") {
                hint = "（分享链接已失效或被取消）"
            }
            throw PanApiError("阿里云盘获取分享凭证失败：\(msg)\(hint)", code: code.isEmpty ? nil : code)
        }
        lock.withLock { shareTokens[cacheKey] = token }
        return token
    }

    public func listShare(shareRef: PanShareRef, parentFid: String) async throws -> [PanFileEntry] {
        let shareToken = try await getShareToken(shareId: shareRef.shareId, passcode: shareRef.passcode)
        let parent = (parentFid.isEmpty || parentFid == "0") ? "root" : parentFid
        var merged: [PanFileEntry] = []
        var marker = ""

        for _ in 0..<100 {
            let body: [String: Any] = [
                "share_id": shareRef.shareId,
                "parent_file_id": parent,
                "limit": AliyunConstants.pageSize,
                "marker": marker,
                "all": false,
                "fields": "*",
                "url_expire_sec": AliyunConstants.downloadUrlExpireSec,
                "order_by": "name",
                "order_direction": "ASC",
            ]
            let res = try await postJson(
                url: apiBase + "/adrive/v2/file/list_by_share",
                body: body,
                shareToken: shareToken
            )
            let items = PanJson.asArray(PanJson.get(res, "items")) ?? []
            if items.isEmpty { break }
            for it in items {
                merged.append(normalizeEntry(it))
            }
            marker = PanJson.asString(PanJson.get(res, "next_marker")) ?? ""
            if marker.isEmpty { break }
        }
        return merged
    }

    public func probeShare(shareRef: PanShareRef) async -> ShareProbeResult {
        guard !shareRef.shareId.isEmpty else {
            return ShareProbeResult(status: .unknown, reason: "分享 ID 为空", reasonKind: .temporarilyUnavailable)
        }
        do {
            let token = try await getShareToken(shareId: shareRef.shareId, passcode: shareRef.passcode)
            if token.isEmpty {
                return ShareProbeResult(
                    status: .unknown,
                    reason: "阿里云盘暂时判断不了（换不到分享凭证），过会儿再试",
                    reasonKind: .temporarilyUnavailable
                )
            }
            return ShareProbeResult(status: .alive, reason: "", reasonKind: .none)
        } catch {
            return ShareProbeClassifier.from(error: error)
        }
    }

    public func getShareDownloadLinks(
        shareRef: PanShareRef,
        files: [PanFileEntry],
        transferFree: Bool
    ) async throws -> [DownloadLink] {
        guard !files.isEmpty else { return [] }
        let shareToken = try await getShareToken(shareId: shareRef.shareId, passcode: shareRef.passcode)
        var results: [DownloadLink] = []
        var lastErr: String?

        for f in files {
            // Hoist storedFolder outside do/catch so errors or cancellations never leak temp folders.
            var storedFolder: String? = nil
            var verifiedFileId: String? = nil
            do {
                var url: String? = nil
                var fallbackRes: Any? = nil

                // 1) Unless explicitly forced transferFree, try transfer-then-own-link first (reliable)
                if !transferFree {
                    let saved = try await saveShareFile(shareRef: shareRef, file: f, shareToken: shareToken)
                    url = saved.url
                    storedFolder = saved.folderId
                    verifiedFileId = saved.fileId
                }

                // 2) Fallback: direct share link endpoint (no drive_id!)
                if url == nil || url!.isEmpty {
                    if let sf = storedFolder {
                        let client = self
                        await Task.detached(priority: .utility) {
                            await client.cleanupStored(ids: [sf])
                        }.value
                        storedFolder = nil
                        verifiedFileId = nil
                    }
                    let body: [String: Any] = [
                        "share_id": shareRef.shareId,
                        "file_id": f.fid,
                        "expire_sec": AliyunConstants.downloadUrlExpireSec,
                    ]
                    if let r = try? await postJson(
                        url: apiBase + "/v2/file/get_share_link_download_url",
                        body: body,
                        shareToken: shareToken
                    ) {
                        fallbackRes = r
                        url = Self.pickDownloadUrl(r) ?? PanJson.asString(PanJson.get(r, "download_url"))
                    }
                }

                guard let finalUrl = url, !finalUrl.isEmpty else {
                    if let sf = storedFolder {
                        let client = self
                        await Task.detached(priority: .utility) {
                            await client.cleanupStored(ids: [sf])
                        }.value
                    }
                    let saveErr = lock.withLock { _lastSaveError }
                    let msg = saveErr.isEmpty ? "未返回下载地址" : saveErr
                    lastErr = "「\(f.name)」取直链失败：\(msg)"
                    continue
                }

                // Aliyun content_hash is SHA-1 (never assign to md5!)
                let sha1 = (f.sha1?.isEmpty == false) ? f.sha1 : PanJson.asString(PanJson.get(fallbackRes, "content_hash"))
                let hasFolder = (storedFolder != nil && !(storedFolder?.isEmpty ?? true))
                results.append(DownloadLink(
                    fid: f.fid,
                    downloadUrl: finalUrl,
                    name: f.name.isEmpty ? (PanJson.asString(PanJson.get(fallbackRes, "name")) ?? f.fid) : f.name,
                    size: f.size > 0 ? f.size : PanJson.asInt64(PanJson.get(fallbackRes, "size")),
                    md5: f.md5,
                    sha1: sha1,
                    sha256: f.sha256,
                    storedId: storedFolder,
                    storedFileId: verifiedFileId,
                    storedIdIsFolder: hasFolder,
                    urlExpiresUnix: LinkQuality.expiresUnix(finalUrl)
                ))
            } catch is CancellationError {
                if let sf = storedFolder {
                    let client = self
                    Task.detached(priority: .utility) {
                        await client.cleanupStored(ids: [sf])
                    }
                }
                throw CancellationError()
            } catch {
                if let sf = storedFolder {
                    let client = self
                    await Task.detached(priority: .utility) {
                        await client.cleanupStored(ids: [sf])
                    }.value
                }
                lastErr = "「\(f.name)」取直链失败：\(error.localizedDescription)"
            }
        }

        if results.isEmpty, let lastErr {
            throw PanApiError(lastErr)
        }
        return results
    }

    private func saveShareFile(
        shareRef: PanShareRef,
        file: PanFileEntry,
        shareToken: String
    ) async throws -> (url: String?, folderId: String?, fileId: String?) {
        var folderId: String? = nil
        lock.withLock { _lastSaveError = "" }
        do {
            try await ensureAccessToken()
            if ownDriveId.isEmpty {
                _ = await validate()
            }
            let drive = try requireOwnDriveId()
            try? await ensureDeviceSession()
            let (at, dev, sig) = lock.withLock { (_accessToken, _deviceId, _deviceSignature) }

            let rootGeZi = try await ensureRootFolder(name: AliyunConstants.transitFolderName, driveId: drive)
            let subName = "t_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
            let mkRes = try await postJson(
                url: apiBase + AliyunConstants.fileCreatePath,
                body: [
                    "drive_id": drive,
                    "parent_file_id": rootGeZi,
                    "name": subName,
                    "type": "folder",
                    "check_name_mode": "refuse",
                ],
                accessToken: at,
                deviceId: dev,
                signature: sig
            )
            guard let fid = PanJson.asString(PanJson.get(mkRes, "file_id")), !fid.isEmpty else {
                let errMsg = "阿里建临时目录失败"
                lock.withLock { _lastSaveError = errMsg }
                return (nil, nil, nil)
            }
            folderId = fid

            // Snapshot existing file IDs before copy so we strictly verify a newly appeared entry.
            var beforeIds = Set<String>()
            if let beforeEntries = try? await listOwnDir(parentId: fid) {
                for e in beforeEntries where !e.isDir && !e.fid.isEmpty {
                    beforeIds.insert(e.fid)
                }
            }

            let cpBody: [String: Any] = [
                "share_id": shareRef.shareId,
                "file_id": file.fid,
                "to_drive_id": drive,
                "to_parent_file_id": fid,
                "auto_rename": true,
            ]
            let cpRes = try await postBatch(innerPath: AliyunConstants.fileCopyPath, innerBody: cpBody, shareToken: shareToken)
            let savedId = PanJson.asString(PanJson.get(cpRes, "file_id")) ?? ""

            // Adaptive polling: 120ms -> 240ms -> 480ms -> 960ms -> 1000ms (up to 15s total).
            var finalId = ""
            var pollDelayMs: UInt64 = 120
            var firstPoll = true
            let pollStart = Date()
            while finalId.isEmpty && Date().timeIntervalSince(pollStart) < 15.0 {
                try Task.checkCancellation()
                if !firstPoll {
                    try await Task.sleep(nanoseconds: pollDelayMs * 1_000_000)
                }
                firstPoll = false

                let entries = try await listOwnDir(parentId: fid)
                for e in entries where !e.isDir {
                    if !beforeIds.isEmpty && beforeIds.contains(e.fid) { continue }
                    if !savedId.isEmpty && e.fid == savedId {
                        finalId = e.fid
                        break
                    }
                    if e.name == file.name {
                        finalId = e.fid
                        break
                    }
                }
                pollDelayMs = Self.nextPollDelayMs(pollDelayMs)
            }

            // Final strict verification pass (never silently pick an unrelated file).
            if finalId.isEmpty {
                let entries = try await listOwnDir(parentId: fid)
                var freshMatchId = ""
                var freshCount = 0
                for e in entries where !e.isDir {
                    if !beforeIds.isEmpty && beforeIds.contains(e.fid) { continue }
                    freshCount += 1
                    if (!savedId.isEmpty && e.fid == savedId) || e.name == file.name {
                        freshMatchId = e.fid
                        break
                    }
                }
                if !freshMatchId.isEmpty {
                    finalId = freshMatchId
                } else {
                    let errMsg = "阿里转存未生效：中转目录里没有出现与源文件同名的新文件（share_id \(shareRef.shareId)，源 file_id \(file.fid)，目录新增 \(freshCount) 个）"
                    lock.withLock { _lastSaveError = errMsg }
                    return (nil, folderId, nil)
                }
            }

            let url = await fetchOwnDownloadUrl(fileId: finalId)
            return (url, folderId, finalId)
        } catch is CancellationError {
            if let sf = folderId {
                let client = self
                Task.detached(priority: .utility) {
                    await client.cleanupStored(ids: [sf])
                }
            }
            throw CancellationError()
        } catch {
            lock.withLock { _lastSaveError = "阿里转存异常：\(error.localizedDescription)" }
            invalidateRootFolderCache()
            return (nil, folderId, nil)
        }
    }

    /// Adaptive polling progression: 120 -> 240 -> 480 -> 960 -> 1000ms.
    public static func nextPollDelayMs(_ current: UInt64) -> UInt64 {
        if current == 0 { return 120 }
        return current < 1000 ? min(current * 2, 1000) : 1000
    }

    /// Extracts direct download URL in strict priority order: `cdn_url` > `url` > `internal_url`.
    public static func pickDownloadUrl(_ res: Any?) -> String? {
        if let cdn = PanJson.asString(PanJson.get(res, "cdn_url")), !cdn.isEmpty { return cdn }
        if let url = PanJson.asString(PanJson.get(res, "url")), !url.isEmpty { return url }
        if let internalUrl = PanJson.asString(PanJson.get(res, "internal_url")), !internalUrl.isEmpty { return internalUrl }
        return nil
    }

    /// 3-tier own-drive download URL resolution:
    /// 1) `POST \(apiBase)/v2/file/get_download_url`
    /// 2) If `domainId` non-empty: `POST https://\(domainId).api.aliyunpds.com/v2/file/get_download_url`
    /// 3) OpenAPI fallback: `POST https://openapi.alipan.com/adrive/v1.0/openFile/getDownloadUrl`
    public func fetchOwnDownloadUrl(fileId: String) async -> String? {
        guard let drive = try? requireOwnDriveId() else { return nil }
        let (at, dev, sig, dom) = lock.withLock { (_accessToken, _deviceId, _deviceSignature, _domainId) }
        let body: [String: Any] = [
            "drive_id": drive,
            "file_id": fileId,
            "expire_sec": AliyunConstants.downloadUrlExpireSec,
        ]
        var lastErr: String? = nil

        // Tier 1: primary API endpoint
        do {
            let res = try await postJson(
                url: apiBase + AliyunConstants.ownDownloadUrlPath,
                body: body,
                accessToken: at,
                deviceId: dev.isEmpty ? nil : dev,
                signature: sig.isEmpty ? nil : sig
            )
            if let url = Self.pickDownloadUrl(res), !url.isEmpty { return url }
            lastErr = PanJson.asString(PanJson.get(res, "message"))
        } catch {
            lastErr = error.localizedDescription
        }

        // Tier 2: regional PDS endpoint (when domain_id is known)
        if !dom.isEmpty {
            do {
                let pdsUrl = "https://\(dom).api.aliyunpds.com/v2/file/get_download_url"
                let res = try await postJson(
                    url: pdsUrl,
                    body: body,
                    accessToken: at,
                    deviceId: dev.isEmpty ? nil : dev,
                    signature: sig.isEmpty ? nil : sig
                )
                if let url = Self.pickDownloadUrl(res), !url.isEmpty { return url }
                lastErr = lastErr ?? PanJson.asString(PanJson.get(res, "message"))
            } catch {
                lastErr = lastErr ?? error.localizedDescription
            }
        }

        // Tier 3: OpenAPI fallback
        do {
            let res = try await postJson(
                url: AliyunConstants.openApiDownloadUrl,
                body: body,
                accessToken: at,
                deviceId: dev.isEmpty ? nil : dev,
                signature: sig.isEmpty ? nil : sig
            )
            if let url = Self.pickDownloadUrl(res), !url.isEmpty { return url }
            lastErr = lastErr ?? PanJson.asString(PanJson.get(res, "message"))
        } catch {
            lastErr = lastErr ?? error.localizedDescription
        }

        lock.withLock {
            _lastSaveError = "阿里三种取链接口都没返回直链（主接口/PDS/OpenAPI；file_id \(fileId)）：\(lastErr ?? "空响应")"
        }
        return nil
    }

    private func ensureRootFolder(name: String, driveId: String) async throws -> String {
        if let cached: String = lock.withLock({
            (_rootFolderCacheName == name && !_rootFolderCacheId.isEmpty) ? _rootFolderCacheId : nil
        }) {
            return cached
        }
        let (at, dev, sig) = lock.withLock { (_accessToken, _deviceId, _deviceSignature) }
        if let existing = await findRootFolder(name: name, driveId: driveId) {
            lock.withLock {
                _rootFolderCacheName = name
                _rootFolderCacheId = existing
            }
            return existing
        }
        let mkRes = try await postJson(
            url: apiBase + AliyunConstants.fileCreatePath,
            body: [
                "drive_id": driveId,
                "parent_file_id": "root",
                "name": name,
                "type": "folder",
                "check_name_mode": "refuse",
            ],
            accessToken: at,
            deviceId: dev,
            signature: sig
        )
        if let fid = PanJson.asString(PanJson.get(mkRes, "file_id")), !fid.isEmpty {
            lock.withLock {
                _rootFolderCacheName = name
                _rootFolderCacheId = fid
            }
            return fid
        }
        if let found = await findRootFolder(name: name, driveId: driveId) {
            lock.withLock {
                _rootFolderCacheName = name
                _rootFolderCacheId = found
            }
            return found
        }
        throw PanApiError("无法创建 GeZi 中转目录")
    }

    private func findRootFolder(name: String, driveId: String) async -> String? {
        let (at, dev, sig) = lock.withLock { (_accessToken, _deviceId, _deviceSignature) }
        guard let res = try? await postJson(
            url: apiBase + AliyunConstants.ownFileListPath,
            body: ["drive_id": driveId, "parent_file_id": "root", "limit": 100],
            accessToken: at,
            deviceId: dev,
            signature: sig
        ) else { return nil }
        for it in PanJson.asArray(PanJson.get(res, "items")) ?? [] {
            if PanJson.asString(PanJson.get(it, "name")) == name,
               (PanJson.asString(PanJson.get(it, "type")) ?? "").lowercased() == "folder" {
                return PanJson.asString(PanJson.get(it, "file_id"))
            }
        }
        return nil
    }

    private func postBatch(innerPath: String, innerBody: [String: Any], shareToken: String) async throws -> Any? {
        let (at, dev, sig) = lock.withLock { (_accessToken, _deviceId, _deviceSignature) }
        let batchBody: [String: Any] = [
            "resource": "file",
            "requests": [[
                "id": "0",
                "method": "POST",
                "url": innerPath,
                "headers": ["Content-Type": "application/json"],
                "body": innerBody,
            ]],
        ]
        let batchRes = try await postJson(
            url: apiBase + AliyunConstants.batchPath,
            body: batchBody,
            accessToken: at,
            shareToken: shareToken,
            deviceId: dev,
            signature: sig
        )
        guard let replies = PanJson.asArray(PanJson.get(batchRes, "responses")), let first = replies.first else {
            throw PanApiError("阿里批量接口未返回 responses")
        }
        let status = PanJson.asInt(PanJson.get(first, "status"))
        let body = PanJson.get(first, "body")
        guard (200..<300).contains(status) else {
            let msg = PanJson.asString(PanJson.get(body, "message")) ?? "HTTP \(status)"
            throw PanApiError("阿里批量操作失败（HTTP \(status)）：\(msg)")
        }
        if let asyncTaskId = PanJson.asString(PanJson.get(body, "async_task_id")), !asyncTaskId.isEmpty {
            for attempt in 0..<80 {
                if attempt > 0 { try await Task.sleep(nanoseconds: 500_000_000) }
                let tRes = try await postJson(
                    url: apiBase + AliyunConstants.asyncTaskGetPath,
                    body: ["async_task_id": asyncTaskId],
                    accessToken: at,
                    deviceId: dev,
                    signature: sig
                )
                let state = (PanJson.asString(PanJson.get(tRes, "state")) ?? "").lowercased()
                if state == "succeed" || state == "success" { break }
                if state == "failed" || state == "fail" || state == "cancelled" {
                    throw PanApiError("阿里异步任务失败：\(PanJson.asString(PanJson.get(tRes, "message")) ?? state)")
                }
            }
        }
        return body
    }

    // MARK: - Own Drive & Deletion

    public func listOwnDir(parentId: String) async throws -> [PanFileEntry] {
        try await ensureDeviceSession()
        let drive = try requireOwnDriveId()
        let (at, dev, sig) = lock.withLock { (_accessToken, _deviceId, _deviceSignature) }
        let parent = (parentId.isEmpty || parentId == "0") ? "root" : parentId

        var result: [PanFileEntry] = []
        var marker = ""
        for _ in 0..<200 {
            var body: [String: Any] = [
                "drive_id": drive,
                "parent_file_id": parent,
                "limit": AliyunConstants.ownPageSize,
                "all": false,
                "fields": "*",
                "url_expire_sec": AliyunConstants.downloadUrlExpireSec,
                "order_by": "name",
                "order_direction": "ASC",
            ]
            if !marker.isEmpty { body["marker"] = marker }

            let res = try await postJson(
                url: apiBase + AliyunConstants.ownFileListPath,
                body: body,
                accessToken: at,
                deviceId: dev,
                signature: sig
            )
            for it in PanJson.asArray(PanJson.get(res, "items")) ?? [] {
                result.append(normalizeEntry(it))
            }
            marker = PanJson.asString(PanJson.get(res, "next_marker")) ?? ""
            if marker.isEmpty { break }
        }
        return result
    }

    public func getOwnDownloadLinks(files: [PanFileEntry]) async throws -> [DownloadLink] {
        guard !files.isEmpty else { return [] }
        try await ensureAccessToken()
        if ownDriveId.isEmpty {
            _ = await validate()
        }
        _ = try requireOwnDriveId()

        var links: [DownloadLink] = []
        for f in files {
            guard let url = await fetchOwnDownloadUrl(fileId: f.fid), !url.isEmpty else { continue }
            links.append(DownloadLink(
                fid: f.fid,
                downloadUrl: url,
                name: f.name,
                size: f.size,
                md5: f.md5,
                sha1: f.sha1,
                sha256: f.sha256,
                urlExpiresUnix: LinkQuality.expiresUnix(url)
            ))
        }
        return links
    }

    public func deleteFiles(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await ensureAccessToken()
        let drive = try requireOwnDriveId()
        let (at, dev, sig) = lock.withLock { (_accessToken, _deviceId, _deviceSignature) }
        var failed = 0
        var firstErr: String?
        for id in ids where !id.isEmpty && id != "root" {
            do {
                _ = try await postJson(
                    url: apiBase + AliyunConstants.recyclebinTrashPath,
                    body: ["drive_id": drive, "file_id": id],
                    accessToken: at,
                    deviceId: dev.isEmpty ? nil : dev,
                    signature: sig.isEmpty ? nil : sig
                )
            } catch {
                failed += 1
                if firstErr == nil { firstErr = error.localizedDescription }
            }
        }
        if failed > 0 {
            throw PanApiError("删除失败 \(failed)/\(ids.count) 项：\(firstErr ?? "未知原因")")
        }
    }

    public func cleanupStored(ids: [String]) async {
        do {
            try await deleteFiles(ids: ids)
        } catch {
            lock.withLock { _lastError = "清理转存临时文件失败：\(error.localizedDescription)" }
        }
    }

    /// Cleans all entries inside the `GeZi` transit folder.
    public func cleanupTransferFolder() async throws -> Int {
        guard isLoggedIn else { return 0 }
        try await ensureAccessToken()
        if ownDriveId.isEmpty {
            _ = await validate()
        }
        let drive = try requireOwnDriveId()
        try? await ensureDeviceSession()
        guard let geziId = await findRootFolder(name: AliyunConstants.transitFolderName, driveId: drive),
              !geziId.isEmpty else {
            return 0
        }
        let entries = try await listOwnDir(parentId: geziId)
        let ids = entries.map(\.fid).filter { !$0.isEmpty && $0 != "root" }
        guard !ids.isEmpty else { return 0 }
        try await deleteFiles(ids: ids)
        return ids.count
    }

    /// Removes legacy root-level temporary folders prefixed with `GeZi临时转存_`.
    public func purgeLegacyTempFolders() async -> Int {
        guard isLoggedIn else { return 0 }
        do {
            let rootEntries = try await listOwnDir(parentId: "root")
            let legacyIds = rootEntries
                .filter { $0.isDir && $0.name.hasPrefix(PanTempFolderConstants.legacyPrefix) && !$0.fid.isEmpty }
                .map(\.fid)
            guard !legacyIds.isEmpty else { return 0 }
            try await deleteFiles(ids: legacyIds)
            return legacyIds.count
        } catch {
            return 0
        }
    }

    public static let deviceLimitUserMessage = "阿里云盘已达登录设备上限，请在官方 App 或网页端移除旧设备后重试"

    public static func isDeviceLimitError(code: String, message: String) -> Bool {
        let lowCode = code.lowercased()
        let lowMsg = message.lowercased()
        return lowCode.contains("devicesessionsignatureinvalid")
            || lowCode.contains("userdeviceoffline")
            || lowCode.contains("maxdevice")
            || lowMsg.contains("devicesessionsignatureinvalid")
            || lowMsg.contains("userdeviceoffline")
            || lowMsg.contains("maxdevice")
            || message.contains("设备数量")
            || message.contains("设备上限")
    }

    // MARK: - HTTP Core

    private func postJson(
        url: String,
        body: [String: Any],
        accessToken: String? = nil,
        shareToken: String? = nil,
        deviceId: String? = nil,
        signature: String? = nil,
        allowTokenRefresh: Bool = true
    ) async throws -> Any? {
        guard let fullUrl = URL(string: url) else { throw PanApiError("无效 URL") }
        let payload = PanJson.serializeData(body)
        var currentAccess = accessToken
        var refreshedOnce = false
        let maxAttempts = 4

        for attempt in 1...maxAttempts {
            var req = URLRequest(url: fullUrl, timeoutInterval: 60)
            req.httpMethod = "POST"
            req.httpBody = payload
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(AliyunConstants.apiUa, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            req.setValue(AliyunConstants.referer, forHTTPHeaderField: "Referer")
            req.setValue(AliyunConstants.origin, forHTTPHeaderField: "Origin")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
            req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
            req.setValue("same-site", forHTTPHeaderField: "Sec-Fetch-Site")

            if let at = currentAccess, !at.isEmpty {
                req.setValue("Bearer \(at)", forHTTPHeaderField: "Authorization")
            }
            if let st = shareToken, !st.isEmpty {
                req.setValue(st, forHTTPHeaderField: AliyunConstants.shareTokenHeader)
            }
            if let dev = deviceId, !dev.isEmpty {
                req.setValue(dev, forHTTPHeaderField: "X-Device-Id")
                req.setValue(AliyunConstants.canary, forHTTPHeaderField: "X-Canary")
                req.setValue(Self.newHexId(), forHTTPHeaderField: "X-Request-Id")
                if let sig = signature, !sig.isEmpty {
                    req.setValue(sig, forHTTPHeaderField: "X-Signature")
                }
            }

            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw PanApiError("无效 HTTP 响应")
            }
            let text = String(data: data, encoding: .utf8) ?? ""
            let status = http.statusCode

            if !(200..<300).contains(status) {
                let errObj = PanJson.deserialize(text)
                let emsg = PanJson.asString(PanJson.get(errObj, "message")) ?? ""
                let ecode = PanJson.asString(PanJson.get(errObj, "code")) ?? ""

                let tokenRejected = status == 401 || (status == 403 && ecode.lowercased().contains("token"))
                if tokenRejected && !refreshedOnce && allowTokenRefresh && (currentAccess?.isEmpty == false) {
                    refreshedOnce = true
                    lock.withLock {
                        _accessToken = ""
                        _accessTokenExpiresAt = .distantPast
                    }
                    if (try? await ensureAccessToken()) != nil {
                        currentAccess = lock.withLock { _accessToken }
                        continue
                    }
                }

                let retriable = status == 429 || status >= 500 || ecode.lowercased().contains("blockexception")
                if retriable && attempt < maxAttempts {
                    try await Task.sleep(nanoseconds: UInt64(1000 * (1 << (attempt - 1))) * 1_000_000)
                    continue
                }
                if retriable {
                    throw PanApiError("阿里云盘限流（\(ecode)）：\(emsg.isEmpty ? "请求过于频繁" : emsg)", code: ecode, httpStatus: status)
                }
                if Self.isDeviceLimitError(code: ecode, message: emsg) {
                    throw PanApiError(Self.deviceLimitUserMessage, code: ecode, httpStatus: status)
                }
                if !emsg.isEmpty {
                    throw PanApiError("阿里云盘返回错误（\(ecode)）：\(emsg)", code: ecode, httpStatus: status)
                }
                throw PanApiError("阿里云盘接口返回 HTTP \(status)：\(PanJson.truncate(text, max: 200))", httpStatus: status)
            }

            guard let obj = PanJson.deserialize(text) else {
                throw PanApiError("阿里云盘接口返回无法解析：\(PanJson.truncate(text, max: 200))")
            }
            return obj
        }
        throw PanApiError("阿里云盘请求失败")
    }

    private func normalizeEntry(_ it: Any) -> PanFileEntry {
        let type = (PanJson.asString(PanJson.get(it, "type")) ?? "").lowercased()
        let fid = PanJson.asString(PanJson.get(it, "file_id")) ?? ""
        return PanFileEntry(
            fid: fid,
            name: PanJson.asString(PanJson.get(it, "name")) ?? "",
            size: PanJson.asInt64(PanJson.get(it, "size")),
            isDir: type == "folder",
            token: fid,
            sha1: PanJson.asString(PanJson.get(it, "content_hash"))
        )
    }

    public static func newHexId() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
