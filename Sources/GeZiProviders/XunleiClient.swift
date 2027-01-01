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

/// Xunlei account login & token refresh service (App SMS / Password + Web refresh_token renewal).
public final class XunleiLoginService {
    public struct LoginResult: Equatable, Sendable {
        public let accessToken: String
        public let refreshToken: String
        public let nickName: String
        public let userId: String

        public var ok: Bool { !accessToken.isEmpty }
    }

    public let deviceId: String
    private let authBase: String
    private let session: URLSession
    private var creditKey: String = ""
    private var smsToken: String = ""
    private var pendingMobile: String = ""
    public private(set) var lastError: String = ""
    public private(set) var lastHttpStatus: Int = 0
    public private(set) var lastErrorCode: String = ""

    /// True when the last auth failure was an explicit server rejection (HTTP 400 / `invalid_grant`).
    public var lastErrorIsHardRejected: Bool {
        if lastHttpStatus == 400 { return true }
        let lowCode = lastErrorCode.lowercased()
        let lowErr = lastError.lowercased()
        return lowCode.contains("invalid_grant")
            || lowCode.contains("invalid_token")
            || lowErr.contains("invalid_grant")
            || lowErr.contains("invalid refresh")
    }

    public init(deviceId: String? = nil, authBase: String? = nil) {
        if let dev = deviceId, XunleiProtocol.isIdentifier(dev) {
            self.deviceId = dev
        } else {
            self.deviceId = XunleiProtocol.newIdentifier()
        }
        self.authBase = (authBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) ?? XunleiConstants.authBase
        let cfg = NetworkProxyOptions.makeSessionConfiguration(timeout: 30, maxConnectionsPerHost: 8, acceptCookies: false)
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public static func normalizeMobile(_ value: String) -> String {
        var digits = value.filter(\.isNumber)
        if digits.count == 13 && digits.hasPrefix("86") {
            digits = String(digits.dropFirst(2))
        }
        return digits
    }

    public static func isMobile(_ value: String) -> Bool {
        let d = normalizeMobile(value)
        return d.count == 11 && d.first == "1"
    }

    public func sendSms(mobile: String) async -> Bool {
        resetError()
        creditKey = ""
        smsToken = ""
        guard Self.isMobile(mobile) else {
            lastError = "请输入正确的手机号（11 位，1 开头）。"
            return false
        }
        let digits = Self.normalizeMobile(mobile)
        var body = XunleiProtocol.baseBody(deviceId: deviceId, sdkVersion: XunleiConstants.smsSdkVersion)
        body["mobile"] = digits
        body["register"] = "0"
        do {
            let res = try await postApp(path: "/xluser.core.login/v3/sendsms", body: body, agent: "android-ok-http-client/xl-acc-sdk/version-5.0.12.512000")
            let errCode = PanJson.asString(PanJson.get(res, "errorCode")) ?? ""
            let err = PanJson.asString(PanJson.get(res, "error")) ?? ""
            let ck = PanJson.asString(PanJson.get(res, "creditkey")) ?? ""
            guard (errCode.isEmpty || errCode == "0") && (err.isEmpty || err == "success") && !ck.isEmpty else {
                lastErrorCode = err.isEmpty ? errCode : err
                lastError = describe(res, fallback: "短信发送失败，请稍后重试。")
                return false
            }
            creditKey = ck
            smsToken = PanJson.asString(PanJson.get(res, "token")) ?? ""
            pendingMobile = digits
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    public func verifySms(code: String) async -> LoginResult? {
        resetError()
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 && trimmed.count <= 8 else {
            lastError = "请输入正确的短信验证码。"
            return nil
        }
        guard !creditKey.isEmpty else {
            lastError = "验证已失效，请重新发送验证码。"
            return nil
        }
        var body = XunleiProtocol.baseBody(deviceId: deviceId, sdkVersion: XunleiConstants.smsSdkVersion, creditKey: creditKey)
        body["mobile"] = pendingMobile
        body["smsCode"] = trimmed
        body["token"] = smsToken
        body["register"] = "0"
        do {
            let res = try await postApp(path: "/xluser.core.login/v3/smslogin", body: body, agent: "android-ok-http-client/xl-acc-sdk/version-5.0.12.512000")
            return try await finishLogin(res, userName: pendingMobile)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    public func loginWithPassword(userName: String, password: String) async -> LoginResult? {
        resetError()
        let account = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty, !password.isEmpty else {
            lastError = "请输入账号和密码。"
            return nil
        }
        var body = XunleiProtocol.baseBody(deviceId: deviceId, sdkVersion: XunleiConstants.passwordSdkVersion)
        body["userName"] = account
        body["passWord"] = password
        body["verifyKey"] = ""
        body["verifyCode"] = ""
        body["isMd5Pwd"] = "0"
        do {
            let res = try await postApp(path: "/xluser.core.login/v3/login", body: body, agent: "android-ok-http-client/xl-acc-sdk/version-5.0.13.513006")
            return try await finishLogin(res, userName: account)
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    public func refreshAppToken(_ refreshToken: String) async -> LoginResult? {
        resetError()
        guard !refreshToken.isEmpty, let url = URL(string: authBase + "/v1/auth/token") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue(XunleiConstants.appUa, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Accept")
        req.setValue(XunleiConstants.appClientId, forHTTPHeaderField: "X-Client-Id")
        req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        req.setValue(XunleiConstants.appVersion, forHTTPHeaderField: "X-Client-Version")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: XunleiConstants.appClientId),
            URLQueryItem(name: "client_secret", value: XunleiConstants.appClientSecret),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken),
        ]
        req.httpBody = comps.percentEncodedQuery?.data(using: .utf8)

        return await parseRefreshResponse(req: req, fallbackRefreshToken: refreshToken)
    }

    public func refreshWebToken(_ refreshToken: String, webDeviceId: String) async -> LoginResult? {
        resetError()
        guard !refreshToken.isEmpty, let url = URL(string: authBase + "/v1/auth/token") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue(XunleiConstants.desktopUa, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("https://pan.xunlei.com", forHTTPHeaderField: "Origin")
        req.setValue("https://pan.xunlei.com/", forHTTPHeaderField: "Referer")
        req.setValue(XunleiConstants.webClientId, forHTTPHeaderField: "X-Client-Id")
        let dev = webDeviceId.isEmpty ? deviceId : webDeviceId
        if !dev.isEmpty { req.setValue(dev, forHTTPHeaderField: "X-Device-Id") }
        req.setValue(XunleiConstants.desktopSecChUa, forHTTPHeaderField: "Sec-Ch-Ua")
        req.setValue(XunleiConstants.desktopSecChUaMobile, forHTTPHeaderField: "Sec-Ch-Ua-Mobile")
        req.setValue(XunleiConstants.desktopSecChUaPlatform, forHTTPHeaderField: "Sec-Ch-Ua-Platform")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = PanJson.serializeData([
            "grant_type": "refresh_token",
            "client_id": XunleiConstants.webClientId,
            "refresh_token": refreshToken,
        ])

        return await parseRefreshResponse(req: req, fallbackRefreshToken: refreshToken)
    }

    private func resetError() {
        lastError = ""
        lastHttpStatus = 0
        lastErrorCode = ""
    }

    private func parseRefreshResponse(req: URLRequest, fallbackRefreshToken: String) async -> LoginResult? {
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            lastHttpStatus = code
            let obj = PanJson.deserialize(data)
            let errCode = PanJson.asString(PanJson.get(obj, "error"))
                ?? PanJson.asString(PanJson.get(obj, "errorCode")) ?? ""
            guard (200..<300).contains(code), let obj else {
                lastErrorCode = errCode
                lastError = "刷新迅雷令牌失败（HTTP \(code)）：\(describe(obj, fallback: "服务端未给出原因"))"
                return nil
            }
            let at = PanJson.asString(PanJson.get(obj, "access_token")) ?? PanJson.asString(PanJson.get(obj, "accessToken")) ?? ""
            let rt = PanJson.asString(PanJson.get(obj, "refresh_token")) ?? PanJson.asString(PanJson.get(obj, "refreshToken")) ?? ""
            guard !at.isEmpty else {
                lastErrorCode = errCode
                lastError = describe(obj, fallback: "刷新迅雷令牌失败。")
                return nil
            }
            return LoginResult(accessToken: at, refreshToken: rt.isEmpty ? fallbackRefreshToken : rt, nickName: "", userId: "")
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    private func finishLogin(_ login: Any?, userName: String) async throws -> LoginResult? {
        let errCode = PanJson.asString(PanJson.get(login, "errorCode")) ?? ""
        let err = PanJson.asString(PanJson.get(login, "error")) ?? ""
        let sessionId = PanJson.asString(PanJson.get(login, "sessionID")) ?? ""
        let verifyType = PanJson.asString(PanJson.get(login, "verifyType")) ?? ""

        guard (errCode == "0" || errCode.isEmpty || err == "success") && !sessionId.isEmpty else {
            lastErrorCode = err.isEmpty ? errCode : err
            if err == "review_panel" || errCode == "1007" || !verifyType.isEmpty {
                lastError = "迅雷要求安全验证，请改用「内嵌登录」。"
            } else {
                lastError = describe(login, fallback: "登录失败，请检查账号、密码或验证码。")
            }
            return nil
        }

        let userId = PanJson.asString(PanJson.get(login, "userID")) ?? ""
        let nickName = PanJson.asString(PanJson.get(login, "nickName")) ?? ""
        let ts = XunleiProtocol.nowTimestamp()
        let captchaBody: [String: Any] = [
            "action": "POST:/auth/signin/token",
            "captcha_token": "",
            "client_id": XunleiConstants.appClientId,
            "device_id": deviceId,
            "meta": [
                "username": userName,
                "client_version": XunleiConstants.appVersion,
                "package_name": XunleiConstants.appPackageName,
                "timestamp": ts,
                "captcha_sign": XunleiProtocol.captchaSign(deviceId: deviceId, timestamp: ts),
                "user_id": userId,
            ],
            "redirect_uri": "xlaccsdk01://xunlei.com/callback?state=harbor",
        ]
        let capRes = try await postApp(path: "/v1/shield/captcha/init", body: captchaBody, agent: XunleiConstants.appUa)
        let capToken = PanJson.asString(PanJson.get(capRes, "captcha_token")) ?? ""
        guard !capToken.isEmpty else {
            lastError = describe(capRes, fallback: "安全验证初始化失败，请重试。")
            return nil
        }

        let tokenBody: [String: Any] = [
            "client_id": XunleiConstants.appClientId,
            "client_secret": XunleiConstants.appClientSecret,
            "provider": "access_end_point_token",
            "signin_token": sessionId,
        ]
        let tokRes = try await postApp(path: "/v1/auth/signin/token", body: tokenBody, agent: XunleiConstants.appUa, captchaToken: capToken)
        let at = PanJson.asString(PanJson.get(tokRes, "access_token")) ?? PanJson.asString(PanJson.get(tokRes, "accessToken")) ?? ""
        let rt = PanJson.asString(PanJson.get(tokRes, "refresh_token")) ?? PanJson.asString(PanJson.get(tokRes, "refreshToken")) ?? ""
        guard !at.isEmpty else {
            lastError = describe(tokRes, fallback: "登录凭证获取失败。")
            return nil
        }
        return LoginResult(accessToken: at, refreshToken: rt, nickName: nickName, userId: userId)
    }

    private func postApp(path: String, body: [String: Any], agent: String, captchaToken: String? = nil) async throws -> Any? {
        guard let url = URL(string: authBase + path) else { throw PanApiError("无效 URL") }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue(agent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Accept")
        req.setValue(XunleiConstants.appClientId, forHTTPHeaderField: "X-Client-Id")
        req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        req.setValue(XunleiConstants.appVersion, forHTTPHeaderField: "X-Client-Version")
        if let cap = captchaToken, !cap.isEmpty {
            req.setValue(cap, forHTTPHeaderField: "X-Captcha-Token")
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = PanJson.serializeData(body)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        lastHttpStatus = status
        if status == 408 || status == 429 || status >= 500 {
            throw PanApiError("迅雷登录服务暂不可用（HTTP \(status)）", httpStatus: status)
        }
        guard let obj = PanJson.deserialize(data) else {
            throw PanApiError("迅雷登录响应无法解析（HTTP \(status)）", httpStatus: status)
        }
        return obj
    }

    private func describe(_ res: Any?, fallback: String) -> String {
        let m = PanJson.asString(PanJson.get(res, "errorDesc"))
            ?? PanJson.asString(PanJson.get(res, "error_description"))
            ?? PanJson.asString(PanJson.get(res, "message"))
            ?? PanJson.asString(PanJson.get(res, "error")) ?? ""
        return m.isEmpty ? fallback : m
    }
}

private struct XunleiCaptchaDeferredError: Error {}

/// Xunlei Cloud Drive provider with one-shot 401 auto-renewal, strict App vs Web captcha routing,
/// JWT aud/sub isolation, share directUrl bypass, `/GeZi` duplicate reuse, `file_restore_own` support,
/// trash-before-batchDelete cleanup, and legacy temp folder pruning.
public final class XunleiClient: PanProvider, PanLegacyTempCleaner {
    private let session: URLSession
    private let apiBase: String
    private let authBase: String

    private let lock = NSLock()
    private var _panToken: String
    private var _captchaToken: String
    private var _refreshToken: String
    private var _webRefreshToken: String
    private var _deviceId: String
    private var _appDeviceId: String
    private var _clientId: String = ""
    private var _userId: String = ""
    private var _accountName: String = ""
    private var _avatarUrl: String = ""
    private var _lastError: String = ""
    private var _lastCaptchaError: String = ""
    private var _loginState: PanLoginState = .unknown
    private var _tokenRenewTried: Bool = false
    private var _lastRenewedOldPanToken: String = ""
    private var _deferCaptcha: Bool = false
    private var _captchaDeferred: Bool = false
    private var sharePassCodeTokens: [String: String] = [:]
    private var shareDirectUrls: [String: String] = [:]

    /// Optional UI-injected WKWebView web-captcha fetcher `(clientId) -> (captcha, deviceId, altDeviceId)`.
    public var captchaRefresher: ((String) async -> (captcha: String?, deviceId: String?, altDeviceId: String?))?

    /// Optional per-instance callback invoked `(oldPanToken, newAccess, newRefresh, fromWeb)` on auto-renewal.
    public var onTokenRenewed: ((String, String, String, Bool) -> Void)?

    private static let callbackLock = NSLock()
    private static var _tokenRenewed: (@Sendable (String, String, String, Bool) -> Void)?
    private static var _captchaInvalidated: (@Sendable () -> Void)?

    /// Process-wide callback invoked `(oldPanToken, newAccess, newRefresh, fromWeb)` whenever 401 auto-renewal succeeds.
    public static var tokenRenewed: (@Sendable (String, String, String, Bool) -> Void)? {
        get { callbackLock.withLock { _tokenRenewed } }
        set { callbackLock.withLock { _tokenRenewed = newValue } }
    }

    /// Process-wide callback invoked when the server rejects a cached web `captcha_token`.
    public static var captchaInvalidated: (@Sendable () -> Void)? {
        get { callbackLock.withLock { _captchaInvalidated } }
        set { callbackLock.withLock { _captchaInvalidated = newValue } }
    }

    public init(
        panToken: String = "",
        captchaToken: String = "",
        deviceId: String = "",
        apiBase: String? = nil,
        authBase: String? = nil,
        refreshToken: String = "",
        webRefreshToken: String = "",
        appDeviceId: String = ""
    ) {
        self._panToken = panToken
        self._captchaToken = captchaToken
        self._refreshToken = refreshToken
        self._webRefreshToken = webRefreshToken
        self.apiBase = (apiBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) ?? XunleiConstants.apiBase
        self.authBase = (authBase?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) ?? XunleiConstants.authBase

        // Preserve dotted web deviceId (`wdi10.<64hex>`) for web captcha matching; normalize bare 32-hex IDs.
        let normalizedDev = XunleiProtocol.normalizeDeviceId(deviceId)
        if !deviceId.isEmpty && deviceId.contains(".") {
            self._deviceId = deviceId
        } else {
            self._deviceId = normalizedDev ?? deviceId
        }

        var resolvedAppDev = XunleiProtocol.normalizeDeviceId(appDeviceId) ?? appDeviceId
        if !XunleiProtocol.isIdentifier(resolvedAppDev) && !XunleiProtocol.isIdentifier(self._deviceId) {
            resolvedAppDev = XunleiProtocol.newIdentifier()
        }
        self._appDeviceId = resolvedAppDev
        if self._deviceId.isEmpty && XunleiProtocol.isIdentifier(resolvedAppDev) {
            self._deviceId = resolvedAppDev
        }

        let cfg = NetworkProxyOptions.makeSessionConfiguration(timeout: 60, maxConnectionsPerHost: 32, acceptCookies: false)
        self.session = URLSession(configuration: cfg)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public var kind: PanKind { .xunlei }
    public var displayName: String { "迅雷云盘" }

    public var capabilities: PanCapabilities {
        PanCapabilities(
            transferFree: false,
            needsCaptcha: true,
            needsSignature: false,
            supportsPasscode: true,
            supportsSubFolder: true,
            requiresLogin: true,
            note: "自动获取验证码 token，分享文件自动转存至 GeZi 目录并在下载结束后清理。"
        )
    }

    public var isLoggedIn: Bool { lock.withLock { !_panToken.isEmpty } }
    public var accountName: String { lock.withLock { _accountName } }
    public var accountId: String { resolveUserId() }
    public var avatarUrl: String { lock.withLock { _avatarUrl } }
    public var lastError: String { lock.withLock { _lastError } }
    public var loginState: PanLoginState { lock.withLock { _loginState } }
    public var currentDeviceId: String { lock.withLock { _deviceId } }
    public var currentCaptchaToken: String { lock.withLock { _captchaToken } }
    public var currentPanToken: String { lock.withLock { _panToken } }
    public var currentWebRefreshToken: String { lock.withLock { _webRefreshToken } }
    public var currentAppRefreshToken: String { lock.withLock { _refreshToken } }
    public var lastRenewedOldPanToken: String { lock.withLock { _lastRenewedOldPanToken } }

    /// When true, `validate()` treats a captcha challenge as valid without opening a WebView; captcha is deferred to actual API use.
    public var deferCaptcha: Bool {
        get { lock.withLock { _deferCaptcha } }
        set { lock.withLock { _deferCaptcha = newValue } }
    }

    public var captchaDeferred: Bool {
        lock.withLock { _captchaDeferred }
    }

    public func setCaptchaToken(_ token: String) {
        lock.withLock { _captchaToken = token }
    }

    public func setAccountProfile(accountName: String, avatarUrl: String) {
        lock.withLock {
            if !accountName.isEmpty { _accountName = accountName }
            if !avatarUrl.isEmpty { _avatarUrl = avatarUrl }
        }
    }

    // MARK: - Validate & Quota

    public func validate() async -> (ok: Bool, nick: String) {
        guard isLoggedIn else {
            lock.withLock {
                _lastError = "缺少 pan_token"
                _loginState = .expired
            }
            return (false, "")
        }
        lock.withLock {
            _loginState = .unknown
            _captchaDeferred = false
        }
        do {
            let res = try await getJson(url: apiBase + "/drive/v1/about", query: fileQuery())
            let name = PanJson.asString(PanJson.get(res, "name"))
                ?? PanJson.asString(PanJson.get(res, "nick_name"))
                ?? PanJson.asString(PanJson.get(res, "user_name")) ?? ""
            let err = PanJson.asString(PanJson.get(res, "error_description"))
                ?? PanJson.asString(PanJson.get(res, "error")) ?? ""
            if !err.isEmpty && name.isEmpty {
                let verdict = PanLoginClassifier.classify(message: err)
                lock.withLock {
                    _lastError = err
                    _loginState = verdict.state
                }
                return (false, "")
            }
            let user = PanJson.get(res, "user")
            let avatar = PanJson.asString(PanJson.get(res, "icon"))
                ?? PanJson.asString(PanJson.get(res, "avatar"))
                ?? PanJson.asString(PanJson.get(res, "avatar_url"))
                ?? PanJson.asString(PanJson.get(res, "portrait"))
                ?? PanJson.asString(PanJson.get(user, "icon"))
                ?? PanJson.asString(PanJson.get(user, "avatar"))
                ?? PanJson.asString(PanJson.get(user, "avatar_url"))
                ?? PanJson.asString(PanJson.get(user, "portrait")) ?? ""
            let finalNick = name.isEmpty ? "迅雷用户" : name
            lock.withLock {
                _accountName = finalNick
                _avatarUrl = avatar
                _lastError = ""
                _loginState = .valid
            }
            return (true, finalNick)
        } catch is XunleiCaptchaDeferredError {
            let nick: String = lock.withLock {
                _lastError = ""
                if _accountName.isEmpty { _accountName = "迅雷用户" }
                _loginState = .valid
                return _accountName
            }
            return (true, nick)
        } catch {
            let msg = error.localizedDescription
            let verdict = PanLoginClassifier.classify(error: error)
            if msg.lowercased().contains("captcha") || msg.contains("验证码") {
                if (try? await listOwnDir(parentId: "")) != nil {
                    let nick: String = lock.withLock {
                        _lastError = ""
                        if _accountName.isEmpty { _accountName = "迅雷用户" }
                        _loginState = .valid
                        return _accountName
                    }
                    return (true, nick)
                }
                lock.withLock {
                    _lastError = msg
                    _loginState = .unknown
                }
                return (false, "")
            }
            lock.withLock {
                _lastError = msg
                _loginState = verdict.state
            }
            return (false, "")
        }
    }

    public func getSpace() async -> PanSpaceInfo {
        guard isLoggedIn else { return PanSpaceInfo() }
        do {
            let res = try await getJson(url: apiBase + "/drive/v1/about", query: fileQuery())
            var total = PanJson.asInt64(PanJson.getPath(res, "quota", "limit"))
            var used = PanJson.asInt64(PanJson.getPath(res, "quota", "usage"))
            if total <= 0 { total = PanJson.asInt64(PanJson.get(res, "space")) }
            if used <= 0 { used = PanJson.asInt64(PanJson.get(res, "space_used")) }
            if total <= 0, let quotas = PanJson.asDict(PanJson.get(res, "quotas")) {
                for (_, val) in quotas {
                    let ql = PanJson.asInt64(PanJson.get(val, "limit"))
                    if ql > 0 {
                        total += ql
                        used += PanJson.asInt64(PanJson.get(val, "usage"))
                    }
                }
            }
            return PanSpaceInfo(total: total, used: used)
        } catch {
            lock.withLock { _lastError = "容量获取失败：\(error.localizedDescription)" }
            return PanSpaceInfo()
        }
    }

    // MARK: - Share API

    public func listShare(shareRef: PanShareRef, parentFid: String) async throws -> [PanFileEntry] {
        let parent = (parentFid.isEmpty || parentFid == "0") ? "" : parentFid
        let isRoot = parent.isEmpty
        var merged: [PanFileEntry] = []
        var seen = Set<String>()
        var pageToken = ""

        for _ in 0..<100 {
            var query: [String: String] = [
                "share_id": shareRef.shareId,
                "limit": "\(XunleiConstants.pageSize)",
                "page_token": pageToken,
                XunleiConstants.deviceIdParam: currentDeviceId,
                XunleiConstants.clientIdParam: resolveClientId(),
            ]
            let url: String
            if isRoot {
                query["pass_code"] = shareRef.passcode
                url = apiBase + XunleiConstants.shareRootPath
            } else {
                query["parent_id"] = parent
                var pct = lock.withLock { sharePassCodeTokens[shareRef.shareId] ?? "" }
                if pct.isEmpty {
                    await primeSharePassCodeToken(shareRef: shareRef)
                    pct = lock.withLock { sharePassCodeTokens[shareRef.shareId] ?? "" }
                }
                query["pass_code_token"] = pct
                url = apiBase + XunleiConstants.shareDetailPath
            }

            let res = try await getJson(url: url, query: query)
            if isRoot {
                let status = PanJson.asString(PanJson.get(res, "share_status")) ?? ""
                if status == "PASS_CODE_EMPTY" || status == "PASS_CODE_NEED" {
                    throw PasscodeRequiredError("该迅雷分享需要提取码，请在提取码框中填写。", isWrongPasscode: false)
                }
                if status == "PASS_CODE_ERROR" {
                    throw PasscodeRequiredError("迅雷分享提取码错误。", isWrongPasscode: true)
                }
                if !status.isEmpty && status.caseInsensitiveCompare("OK") != .orderedSame {
                    let statusText = PanJson.asString(PanJson.get(res, "share_status_text")) ?? ""
                    if status == "SENSITIVE_RESOURCE" {
                        throw PanApiError("该迅雷分享涉及敏感资源，无法访问。", code: "SENSITIVE_RESOURCE")
                    }
                    throw PanApiError("迅雷分享已失效\(statusText.isEmpty ? "。" : "：\(statusText)")", code: status)
                }
                if let pct = PanJson.asString(PanJson.get(res, "pass_code_token")), !pct.isEmpty {
                    lock.withLock { sharePassCodeTokens[shareRef.shareId] = pct }
                }
            }

            guard let files = PanJson.asArray(PanJson.get(res, "files")) ?? PanJson.asArray(PanJson.get(res, "list")) else {
                let msg = PanJson.asString(PanJson.get(res, "error_description"))
                    ?? PanJson.asString(PanJson.get(res, "message"))
                    ?? PanJson.asString(PanJson.get(res, "error")) ?? "未返回文件列表"
                throw PanApiError("迅雷云盘读取分享失败：\(msg)")
            }

            var added = 0
            for it in files {
                let e = normalizeEntry(it, recordDirectUrl: true)
                if !e.fid.isEmpty && !seen.insert(e.fid).inserted { continue }
                merged.append(e)
                added += 1
            }
            pageToken = PanJson.asString(PanJson.get(res, "next_page_token")) ?? ""
            if added == 0 || pageToken.isEmpty { break }
        }
        return merged
    }

    public func probeShare(shareRef: PanShareRef) async -> ShareProbeResult {
        guard !shareRef.shareId.isEmpty else {
            return ShareProbeResult(status: .unknown, reason: "分享 ID 为空", reasonKind: .temporarilyUnavailable)
        }
        do {
            let query: [String: String] = [
                "share_id": shareRef.shareId,
                "pass_code": shareRef.passcode,
                "limit": "1",
                "page_token": "",
                XunleiConstants.deviceIdParam: currentDeviceId,
                XunleiConstants.clientIdParam: resolveClientId(),
            ]
            let res = try await getJson(url: apiBase + XunleiConstants.shareRootPath, query: query)
            let status = PanJson.asString(PanJson.get(res, "share_status")) ?? ""
            if status == "PASS_CODE_ERROR" {
                return ShareProbeResult(status: .unknown, reason: "提取码不对，暂时判断不了", reasonKind: .passcodeWrong)
            }
            if status == "PASS_CODE_EMPTY" || status == "PASS_CODE_NEED" {
                return ShareProbeResult(status: .unknown, reason: "需要提取码才能判断", reasonKind: .passcodeRequired)
            }
            if !status.isEmpty && status.caseInsensitiveCompare("OK") != .orderedSame {
                let statusText = PanJson.asString(PanJson.get(res, "share_status_text")) ?? ""
                if status == "SENSITIVE_RESOURCE" {
                    return ShareProbeResult(status: .invalid, reason: "分享内容涉及敏感资源，无法访问", reasonKind: .invalidShare)
                }
                return ShareProbeResult(
                    status: .invalid,
                    reason: statusText.isEmpty ? "链接已失效" : statusText,
                    reasonKind: .invalidShare
                )
            }

            let err = PanJson.asString(PanJson.get(res, "error_description"))
                ?? PanJson.asString(PanJson.get(res, "message"))
                ?? PanJson.asString(PanJson.get(res, "error")) ?? ""
            if !err.isEmpty
                && PanJson.asArray(PanJson.get(res, "files")) == nil
                && PanJson.asArray(PanJson.get(res, "list")) == nil {
                if ShareProbeClassifier.looksInvalidByWording(err) {
                    return ShareProbeResult(status: .invalid, reason: "链接已失效", reasonKind: .invalidShare)
                }
                return ShareProbeResult(
                    status: .unknown,
                    reason: "迅雷云盘暂时判断不了，过会儿再试",
                    reasonKind: .temporarilyUnavailable
                )
            }
            return ShareProbeResult(status: .alive, reason: "", reasonKind: .none)
        } catch {
            return ShareProbeClassifier.from(error: error)
        }
    }

    private func primeSharePassCodeToken(shareRef: PanShareRef) async {
        let query: [String: String] = [
            "share_id": shareRef.shareId,
            "pass_code": shareRef.passcode,
            "limit": "1",
            "page_token": "",
            XunleiConstants.deviceIdParam: currentDeviceId,
            XunleiConstants.clientIdParam: resolveClientId(),
        ]
        if let res = try? await getJson(url: apiBase + XunleiConstants.shareRootPath, query: query),
           let pct = PanJson.asString(PanJson.get(res, "pass_code_token")), !pct.isEmpty {
            lock.withLock { sharePassCodeTokens[shareRef.shareId] = pct }
        }
    }

    // MARK: - Share Transfer & Download Links

    public func getShareDownloadLinks(
        shareRef: PanShareRef,
        files: [PanFileEntry],
        transferFree: Bool
    ) async throws -> [DownloadLink] {
        guard !files.isEmpty else { return [] }
        var pct = lock.withLock { sharePassCodeTokens[shareRef.shareId] ?? "" }
        if pct.isEmpty {
            await primeSharePassCodeToken(shareRef: shareRef)
            pct = lock.withLock { sharePassCodeTokens[shareRef.shareId] ?? "" }
        }

        var results: [DownloadLink] = []
        var pending: [PanFileEntry] = []
        let nowUnix = Int64(Date().timeIntervalSince1970)

        // Direct URL bypass when fresh (zero-transfer optimization from share listing).
        for f in files {
            if let direct = lock.withLock({ shareDirectUrls[f.fid] }), !direct.isEmpty {
                let exp = LinkQuality.expiresUnix(direct)
                if exp == 0 || (exp - nowUnix) >= LinkQuality.shortLifetimeSeconds {
                    results.append(DownloadLink(
                        fid: f.fid,
                        downloadUrl: direct,
                        name: f.name,
                        size: f.size,
                        md5: Self.normalizeMd5OrNull(f.md5),
                        sha1: f.sha1,
                        sha256: f.sha256,
                        urlExpiresUnix: exp
                    ))
                    continue
                }
            }
            pending.append(f)
        }
        if pending.isEmpty {
            return results
        }

        var trash: [String] = []
        var handedOffIds = Set<String>()
        var lastErr: String?

        defer {
            let orphans = trash.filter { !handedOffIds.contains($0) }
            if !orphans.isEmpty {
                let client = self
                Task.detached(priority: .utility) {
                    await client.cleanupStored(ids: orphans)
                }
            }
        }

        let tempFolderId = try await ensureTempFolder()

        // Inspect existing /GeZi entries to reuse already-transferred copies instead of duplicating.
        var existingByName: [String: String] = [:]
        var existingByNameOnly: [String: String] = [:]
        if let listing = try? await listOwnDir(parentId: tempFolderId) {
            for e in listing where !e.isDir && !e.fid.isEmpty && !e.name.isEmpty {
                let key = "\(e.name)|\(e.size)"
                if existingByName[key] == nil {
                    existingByName[key] = e.fid
                }
                if existingByNameOnly[e.name] == nil {
                    existingByNameOnly[e.name] = e.fid
                }
            }
        }

        for f in pending {
            try Task.checkCancellation()
            do {
                var reused = false
                var ownFile = false
                var storedId: String? = nil

                let lookupKey = "\(f.name)|\(f.size > 0 ? f.size : 0)"
                if !f.name.isEmpty, let hit = existingByName.removeValue(forKey: lookupKey) {
                    storedId = hit
                    reused = true
                    existingByNameOnly.removeValue(forKey: f.name)
                } else if !f.name.isEmpty, f.size <= 0, let hit = existingByNameOnly.removeValue(forKey: f.name) {
                    storedId = hit
                    reused = true
                }

                if storedId == nil || storedId!.isEmpty {
                    do {
                        storedId = try await restoreShareFile(shareRef: shareRef, passCodeToken: pct, file: f, parentId: tempFolderId)
                        if let sid = storedId, !sid.isEmpty {
                            trash.append(sid)
                        }
                    } catch where Self.isRestoreOwnError(error) {
                        // Xunlei refuses restoring your own share into your own drive; fetch detail directly by original fid.
                        ownFile = true
                    }
                }

                if !ownFile && (storedId == nil || storedId!.isEmpty) {
                    lastErr = "「\(f.name)」转存后未返回文件 ID"
                    continue
                }
                let detailId = ownFile ? f.fid : (storedId ?? "")
                guard !detailId.isEmpty else {
                    lastErr = "「\(f.name)」取直链失败：文件 ID 为空"
                    continue
                }

                let detail = try await fetchFileDetail(fid: detailId)
                guard let url = Self.extractDownloadUrl(detail), !url.isEmpty else {
                    lastErr = "「\(f.name)」未返回直链"
                    continue
                }

                let resolvedMd5 = Self.normalizeMd5OrNull(f.md5)
                    ?? Self.normalizeMd5OrNull(PanJson.asString(PanJson.get(detail, "hash")))
                let effectiveStoredId: String? = (ownFile || reused) ? nil : storedId
                let effectiveStoredFileId: String? = ownFile ? nil : storedId
                let effectiveReusedId: String? = (!ownFile && reused) ? storedId : nil

                results.append(DownloadLink(
                    fid: f.fid,
                    downloadUrl: url,
                    name: f.name,
                    size: f.size > 0 ? f.size : PanJson.asInt64(PanJson.get(detail, "size")),
                    md5: resolvedMd5,
                    sha1: f.sha1,
                    sha256: f.sha256,
                    storedId: effectiveStoredId,
                    storedFileId: effectiveStoredFileId,
                    storedIdIsFolder: false,
                    reusedStoredId: effectiveReusedId,
                    urlExpiresUnix: LinkQuality.expiresUnix(url)
                ))
                if let handed = effectiveStoredId, !handed.isEmpty {
                    handedOffIds.insert(handed)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastErr = "「\(f.name)」取直链失败：\(error.localizedDescription)"
            }
        }

        if results.isEmpty, let lastErr {
            throw PanApiError(lastErr)
        }
        return results
    }

    public func getOwnDownloadLinks(files: [PanFileEntry]) async throws -> [DownloadLink] {
        guard !files.isEmpty else { return [] }
        try PanLoginGuard.requireLogin(kind: .xunlei, isLoggedIn: isLoggedIn, action: "获取自有文件直链")
        var results: [DownloadLink] = []
        for f in files {
            let detail = try await fetchFileDetail(fid: f.fid)
            guard let url = Self.extractDownloadUrl(detail), !url.isEmpty else { continue }
            let resolvedMd5 = Self.normalizeMd5OrNull(f.md5)
                ?? Self.normalizeMd5OrNull(PanJson.asString(PanJson.get(detail, "hash")))
            results.append(DownloadLink(
                fid: f.fid,
                downloadUrl: url,
                name: f.name,
                size: f.size,
                md5: resolvedMd5,
                sha1: f.sha1,
                sha256: f.sha256,
                urlExpiresUnix: LinkQuality.expiresUnix(url)
            ))
        }
        return results
    }

    public func listOwnDir(parentId: String) async throws -> [PanFileEntry] {
        guard isLoggedIn else { throw PanApiError("迅雷云盘未登录：缺少 pan_token。", code: "LOGIN_REQUIRED", httpStatus: 401) }
        var result: [PanFileEntry] = []
        var offset: Int64 = 0
        var pageToken = ""
        var triedRenew = false
        let parent = (parentId.isEmpty || parentId == "0") ? "" : parentId

        var page = 0
        while page < 200 {
            var q = fileQuery()
            q["parent_id"] = parent
            q["limit"] = "\(XunleiConstants.pageSize)"
            q["with_audit"] = "true"
            q["filters"] = XunleiConstants.notTrashedFilter
            if !pageToken.isEmpty {
                q["page_token"] = pageToken
            } else {
                q["offset"] = "\(offset)"
            }
            let res = try await getJson(url: apiBase + XunleiConstants.filesPath, query: q)
            let files = PanJson.asArray(PanJson.get(res, "files")) ?? PanJson.asArray(PanJson.get(res, "list"))

            // Web token expiry sometimes returns HTTP 200 + empty `files: []` on page 0.
            // Attempt one silent renewal before accepting an empty root listing.
            if page == 0, let files, files.isEmpty, !triedRenew,
               !isAppToken(), !currentWebRefreshToken.isEmpty {
                triedRenew = true
                if await tryRenewToken() {
                    continue
                }
                throw PanApiError("迅雷登录已过期，请重新登录。", code: "LOGIN_EXPIRED", httpStatus: 401)
            }

            guard let files else {
                if page == 0 {
                    throw PanApiError("迅雷云盘列目录失败：\(PanJson.asString(PanJson.get(res, "error_description")) ?? "未返回文件列表")")
                }
                break
            }
            for it in files { result.append(normalizeEntry(it, recordDirectUrl: false)) }
            let next = PanJson.asString(PanJson.get(res, "next_page_token")) ?? ""
            if !next.isEmpty {
                pageToken = next
                page += 1
                continue
            }
            if files.count < XunleiConstants.pageSize { break }
            pageToken = ""
            offset += Int64(files.count)
            page += 1
        }
        return result
    }

    /// Moves files to trash (`PATCH /drive/v1/files/{id}/trash`) BEFORE `files:batchDelete` so storage quota is actually freed.
    public func deleteFiles(ids: [String]) async throws {
        let validIds = ids.filter { !$0.isEmpty }
        guard !validIds.isEmpty else { return }
        try PanLoginGuard.requireLogin(kind: .xunlei, isLoggedIn: isLoggedIn, action: "删除网盘文件")
        try await batchDelete(ids: validIds)
    }

    public func cleanupStored(ids: [String]) async {
        let validIds = ids.filter { !$0.isEmpty }
        guard !validIds.isEmpty else { return }
        do {
            try await batchDelete(ids: validIds)
        } catch {
            lock.withLock { _lastError = "清理转存临时文件失败：\(error.localizedDescription)" }
        }
    }

    /// Empties all transferred files inside the `/GeZi` transit folder and returns the count deleted.
    public func purgeTempFolder() async -> Int {
        guard isLoggedIn else { return 0 }
        guard let tempId = await findRootFolder(name: XunleiConstants.tempFolderName), !tempId.isEmpty else {
            return 0
        }
        do {
            let listing = try await listOwnDir(parentId: tempId)
            let ids = listing.filter { !$0.isDir && !$0.fid.isEmpty }.map(\.fid)
            guard !ids.isEmpty else { return 0 }
            try await batchDelete(ids: ids)
            return ids.count
        } catch {
            lock.withLock { _lastError = "清空迅雷中转文件夹失败：\(error.localizedDescription)" }
            return 0
        }
    }

    public func cleanupTransferFolder() async throws -> Int {
        guard isLoggedIn else { return 0 }
        guard let tempId = await findRootFolder(name: XunleiConstants.tempFolderName), !tempId.isEmpty else {
            return 0
        }
        let listing = try await listOwnDir(parentId: tempId)
        let ids = listing.filter { !$0.fid.isEmpty }.map(\.fid)
        guard !ids.isEmpty else { return 0 }
        try await batchDelete(ids: ids)
        return ids.count
    }

    /// Removes legacy root-level temporary folders prefixed with `GeZi临时转存_`.
    public func purgeLegacyTempFolders() async -> Int {
        guard isLoggedIn else { return 0 }
        do {
            let rootEntries = try await listOwnDir(parentId: "")
            let legacyIds = rootEntries
                .filter { $0.isDir && $0.name.hasPrefix(PanTempFolderConstants.legacyPrefix) && !$0.fid.isEmpty }
                .map(\.fid)
            guard !legacyIds.isEmpty else { return 0 }
            try await batchDelete(ids: legacyIds)
            return legacyIds.count
        } catch {
            return 0
        }
    }

    // MARK: - Helpers

    private func batchDelete(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        for id in ids where !id.isEmpty {
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            do {
                _ = try await sendWithCaptcha(
                    url: apiBase + "/drive/v1/files/\(escaped)/trash",
                    query: nil,
                    method: "PATCH",
                    jsonBody: nil
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Already in recycle bin or deleted -> proceed to batchDelete
            }
        }
        _ = try await postJson(path: XunleiConstants.batchDeletePath, body: ["ids": ids, "space": ""])
    }

    private func ensureTempFolder() async throws -> String {
        if let existing = await findRootFolder(name: XunleiConstants.tempFolderName) { return existing }
        let res = try await postJson(
            path: XunleiConstants.filesPath,
            body: ["name": XunleiConstants.tempFolderName, "parent_id": "", "kind": "drive#folder"]
        )
        let node = PanJson.get(res, "file") ?? res
        guard let id = PanJson.asString(PanJson.get(node, "id")), !id.isEmpty else {
            throw PanApiError("迅雷云盘：创建临时转存目录失败")
        }
        return id
    }

    private func findRootFolder(name: String) async -> String? {
        var q = fileQuery()
        q["parent_id"] = ""
        q["limit"] = "100"
        q["filters"] = XunleiConstants.notTrashedFilter
        guard let res = try? await getJson(url: apiBase + XunleiConstants.filesPath, query: q) else { return nil }
        for it in PanJson.asArray(PanJson.get(res, "files")) ?? [] {
            let n = PanJson.asString(PanJson.get(it, "name")) ?? ""
            let k = (PanJson.asString(PanJson.get(it, "kind")) ?? "").lowercased()
            if n == name && k.contains("folder") {
                return PanJson.asString(PanJson.get(it, "id"))
            }
        }
        return nil
    }

    private func restoreShareFile(
        shareRef: PanShareRef,
        passCodeToken: String,
        file: PanFileEntry,
        parentId: String
    ) async throws -> String? {
        let body: [String: Any] = [
            "share_id": shareRef.shareId,
            "pass_code": shareRef.passcode,
            "pass_code_token": passCodeToken,
            "parent_id": parentId,
            "ancestor_ids": [String](),
            "file_ids": [file.fid],
            "specify_parent_id": true,
        ]
        let res = try await postJson(path: XunleiConstants.shareRestorePath, body: body)
        if let traceStr = PanJson.asString(PanJson.getPath(res, "params", "trace_file_ids")),
           let traceObj = PanJson.deserialize(traceStr),
           let mapped = PanJson.asString(PanJson.get(traceObj, file.fid)), !mapped.isEmpty {
            return mapped
        }
        for key in ["recycle_files", "restore_files", "files"] {
            if let arr = PanJson.asArray(PanJson.get(res, key)), let first = arr.first,
               let id = PanJson.asString(PanJson.get(first, "id")), !id.isEmpty {
                return id
            }
        }
        return PanJson.asString(PanJson.get(res, "file_id"))
    }

    private func fetchFileDetail(fid: String) async throws -> Any? {
        let escaped = fid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fid
        let url = apiBase + "/drive/v1/files/\(escaped)"
        let res = try await getJson(url: url, query: fileDetailQuery())
        if let u = Self.extractDownloadUrl(res), !u.isEmpty { return res }
        return try await getJson(url: url, query: fileQuery())
    }

    /// Detects Xunlei's "cannot restore own share file" error (`file_restore_own` or `error_code: 9`).
    public static func isRestoreOwnError(_ error: Error) -> Bool {
        let msg = (error as? PanApiError)?.message ?? error.localizedDescription
        if msg.lowercased().contains("file_restore_own") { return true }
        return msg.contains("\"error_code\":9") || msg.contains("\"error_code\": 9")
    }

    /// Priority: `links["application/octet-stream"].url` (original/VIP) > `web_content_link` > `medias[].link.url` > `download_url`.
    public static func extractDownloadUrl(_ res: Any?) -> String? {
        if let octet = PanJson.asString(PanJson.getPath(res, "links", "application/octet-stream", "url")), !octet.isEmpty {
            return octet
        }
        if let direct = PanJson.asString(PanJson.get(res, "web_content_link")), !direct.isEmpty {
            return direct
        }
        if let medias = PanJson.asArray(PanJson.get(res, "medias")) {
            for m in medias {
                if let u = PanJson.asString(PanJson.getPath(m, "link", "url")), !u.isEmpty { return u }
            }
        }
        return PanJson.asString(PanJson.get(res, "download_url"))
    }

    /// Accepts strictly 32-char hexadecimal MD5 strings only (rejects Xunlei's 40-char GCID).
    public static func normalizeMd5OrNull(_ value: String?) -> String? {
        guard let value else { return nil }
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count == 32 else { return nil }
        let valid = s.unicodeScalars.allSatisfy { sc in
            let v = sc.value
            return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x46) || (v >= 0x61 && v <= 0x66)
        }
        return valid ? s : nil
    }

    private func fileQuery() -> [String: String] {
        [
            XunleiConstants.deviceIdParam: currentDeviceId,
            XunleiConstants.clientIdParam: resolveClientId(),
        ]
    }

    private func fileDetailQuery() -> [String: String] {
        var q = fileQuery()
        q["_magic"] = "2021"
        q["usage"] = "PLAY"
        q["thumbnail_size"] = "SIZE_LARGE"
        q["with"] = #"["hdr10","subtitle_files","task","public_share_tag"]"#
        return q
    }

    // MARK: - HTTP + One-shot 401 Auto-Renew + Strict App vs Web Captcha Routing

    private struct SendOutcome {
        let payload: Any?
        let needsCaptcha: Bool
        let errorText: String
    }

    private func getJson(url: String, query: [String: String]) async throws -> Any? {
        try await sendWithCaptcha(url: url, query: query, method: "GET", jsonBody: nil)
    }

    private func postJson(path: String, body: [String: Any]) async throws -> Any? {
        try await sendWithCaptcha(url: apiBase + path, query: nil, method: "POST", jsonBody: PanJson.serializeData(body))
    }

    private func tryRenewToken() async -> Bool {
        let (oldPan, appRt, webRt, appDev, webDev) = lock.withLock {
            (_panToken, _refreshToken, _webRefreshToken, _appDeviceId, _deviceId)
        }
        guard !appRt.isEmpty || !webRt.isEmpty else { return false }

        let resolvedAppDev: String
        if XunleiProtocol.isIdentifier(appDev) {
            resolvedAppDev = appDev
        } else if XunleiProtocol.isIdentifier(webDev) {
            resolvedAppDev = webDev
        } else {
            resolvedAppDev = XunleiProtocol.newIdentifier()
        }

        let req = XunleiRefreshRequest(
            panToken: oldPan,
            appRefreshToken: appRt,
            webRefreshToken: webRt,
            appDeviceId: resolvedAppDev,
            webDeviceId: webDev,
            authBase: authBase
        )
        let outcome = await XunleiTokenRenewer.shared.renew(req)
        guard outcome.ok, !outcome.accessToken.isEmpty else {
            return false
        }

        lock.withLock {
            _lastRenewedOldPanToken = oldPan
            _panToken = outcome.accessToken
            if outcome.fromWeb {
                if !outcome.refreshToken.isEmpty { _webRefreshToken = outcome.refreshToken }
            } else {
                if !outcome.refreshToken.isEmpty { _refreshToken = outcome.refreshToken }
                if XunleiProtocol.isIdentifier(outcome.deviceId) { _appDeviceId = outcome.deviceId }
            }
            _clientId = ""
            _userId = ""
        }

        onTokenRenewed?(oldPan, outcome.accessToken, outcome.refreshToken, outcome.fromWeb)
        Self.tokenRenewed?(oldPan, outcome.accessToken, outcome.refreshToken, outcome.fromWeb)
        return true
    }

    private func sendWithCaptcha(
        url: String,
        query: [String: String]?,
        method: String,
        jsonBody: Data?,
        allowTokenRenew: Bool = true
    ) async throws -> Any? {
        var q = query
        let isApp = isAppToken()

        lock.withLock {
            if isApp && XunleiProtocol.isIdentifier(_appDeviceId) {
                _deviceId = _appDeviceId
            } else if _deviceId.isEmpty {
                if XunleiProtocol.isIdentifier(_appDeviceId) {
                    _deviceId = _appDeviceId
                } else {
                    let generated = XunleiProtocol.newIdentifier()
                    _deviceId = generated
                    _appDeviceId = generated
                }
            }
        }

        func syncQueryIds() {
            let dev = currentDeviceId
            let cid = resolveClientId()
            if !dev.isEmpty, q?[XunleiConstants.deviceIdParam] != nil {
                q?[XunleiConstants.deviceIdParam] = dev
            }
            if !cid.isEmpty, q?[XunleiConstants.clientIdParam] != nil {
                q?[XunleiConstants.clientIdParam] = cid
            }
        }
        syncQueryIds()

        let firstUrl = NetworkProxyOptions.buildURL(base: url, query: q, omitEmpty: true)
        let first: SendOutcome
        do {
            first = try await sendOnce(fullUrl: firstUrl, method: method, jsonBody: jsonBody)
        } catch let err as PanApiError where err.httpStatus == 401 && allowTokenRenew {
            let shouldTry: Bool = lock.withLock {
                if _tokenRenewTried { return false }
                _tokenRenewTried = true
                return true
            }
            guard shouldTry, await tryRenewToken() else {
                throw err
            }
            return try await sendWithCaptcha(
                url: url,
                query: q,
                method: method,
                jsonBody: jsonBody,
                allowTokenRenew: false
            )
        }

        if !first.needsCaptcha { return first.payload }

        if deferCaptcha {
            lock.withLock { _captchaDeferred = true }
            throw XunleiCaptchaDeferredError()
        }

        let action = "\(method):\(urlPathOf(url))"
        var fresh: String? = nil
        var altDevice: String? = nil
        var webError: String? = nil

        // Strict App vs Web captcha routing: NEVER mix App captcha with Web token (causes client_id not match).
        if isApp {
            fresh = await initAppCaptcha(action: action)
        } else if let refresher = captchaRefresher {
            if !currentCaptchaToken.isEmpty {
                Self.captchaInvalidated?()
            }
            let got = await refresher(resolveClientId())
            if let cap = got.captcha, !cap.isEmpty {
                fresh = cap
                if let d = got.deviceId, !d.isEmpty {
                    lock.withLock { _deviceId = d }
                    syncQueryIds()
                }
                altDevice = got.altDeviceId
            } else {
                webError = "网页验证码获取失败"
            }
        } else {
            webError = "未配置网页验证码刷新器"
        }

        guard let token = fresh, !token.isEmpty else {
            let why = isApp ? lock.withLock { _lastCaptchaError } : (webError ?? "网页验证码获取失败")
            throw PanApiError(
                isApp
                    ? "迅雷云盘要求验证码，但自动申请 captcha_token 失败\(why.isEmpty ? "" : "（\(why)）")"
                    : "迅雷云盘要求验证码，但网页验证码获取失败（\(why)）"
            )
        }

        lock.withLock { _captchaToken = token }
        syncQueryIds()
        let secondUrl = NetworkProxyOptions.buildURL(base: url, query: q, omitEmpty: true)
        var second = try await sendOnce(fullUrl: secondUrl, method: method, jsonBody: jsonBody)
        if !second.needsCaptcha { return second.payload }

        if let alt = altDevice, !alt.isEmpty, alt != currentDeviceId {
            lock.withLock { _deviceId = alt }
            syncQueryIds()
            let thirdUrl = NetworkProxyOptions.buildURL(base: url, query: q, omitEmpty: true)
            let third = try await sendOnce(fullUrl: thirdUrl, method: method, jsonBody: jsonBody)
            if !third.needsCaptcha { return third.payload }
            second = third
        }

        // One forced refresh retry for web captcha in case a cached token just expired.
        if !isApp, let refresher = captchaRefresher {
            Self.captchaInvalidated?()
            let retryGot = await refresher(resolveClientId())
            if let cap = retryGot.captcha, !cap.isEmpty {
                lock.withLock {
                    _captchaToken = cap
                    if let d = retryGot.deviceId, !d.isEmpty { _deviceId = d }
                }
                syncQueryIds()
                let retryUrl = NetworkProxyOptions.buildURL(base: url, query: q, omitEmpty: true)
                let retryOutcome = try await sendOnce(fullUrl: retryUrl, method: method, jsonBody: jsonBody)
                if !retryOutcome.needsCaptcha { return retryOutcome.payload }
                if let alt2 = retryGot.altDeviceId, !alt2.isEmpty, alt2 != currentDeviceId {
                    lock.withLock { _deviceId = alt2 }
                    syncQueryIds()
                    let retryAltUrl = NetworkProxyOptions.buildURL(base: url, query: q, omitEmpty: true)
                    let retryAlt = try await sendOnce(fullUrl: retryAltUrl, method: method, jsonBody: jsonBody)
                    if !retryAlt.needsCaptcha { return retryAlt.payload }
                    second = retryAlt
                } else {
                    second = retryOutcome
                }
            }
        }

        throw PanApiError("迅雷云盘验证码刷新后仍失败：\(PanJson.truncate(second.errorText, max: 200))")
    }

    private func sendOnce(fullUrl: String, method: String, jsonBody: Data?) async throws -> SendOutcome {
        guard let url = URL(string: fullUrl) else { throw PanApiError("无效 URL") }
        let maxAttempts = 3

        for attempt in 1...maxAttempts {
            var req = URLRequest(url: url, timeoutInterval: 60)
            req.httpMethod = method
            if let jsonBody {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = jsonBody
            }
            req.setValue(XunleiConstants.apiUa, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            req.setValue(XunleiConstants.referer, forHTTPHeaderField: "Referer")
            req.setValue(XunleiConstants.origin, forHTTPHeaderField: "Origin")
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
            req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
            req.setValue("same-site", forHTTPHeaderField: "Sec-Fetch-Site")
            req.setValue(XunleiConstants.clientVersion, forHTTPHeaderField: "X-Client-Version")

            let (tok, dev, cap) = lock.withLock { (_panToken, _deviceId, _captchaToken) }
            if !dev.isEmpty { req.setValue(dev, forHTTPHeaderField: "X-Device-Id") }
            if !tok.isEmpty { req.setValue("Bearer \(tok)", forHTTPHeaderField: XunleiConstants.authorizationHeader) }
            if !cap.isEmpty { req.setValue(cap, forHTTPHeaderField: XunleiConstants.captchaTokenHeader) }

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
                throw PanApiError("迅雷云盘网络请求失败：\(error.localizedDescription)")
            }

            guard let http = resp as? HTTPURLResponse else { throw PanApiError("无效 HTTP 响应") }
            let text = String(data: data, encoding: .utf8) ?? ""
            let obj = PanJson.deserialize(text)
            let err = PanJson.asString(PanJson.get(obj, "error")) ?? ""
            if err == "captcha_required" || err == "captcha_invalid" {
                return SendOutcome(payload: nil, needsCaptcha: true, errorText: text)
            }

            let status = http.statusCode
            if (status == 429 || status == 408 || status >= 500) && attempt < maxAttempts {
                try await Task.sleep(nanoseconds: UInt64(1000 * (1 << (attempt - 1))) * 1_000_000)
                continue
            }

            guard (200..<300).contains(status) else {
                throw PanApiError(
                    "迅雷云盘接口返回 HTTP \(status)：\(PanJson.truncate(text, max: 200))",
                    code: err.isEmpty ? nil : err,
                    httpStatus: status
                )
            }
            guard let obj else {
                throw PanApiError("迅雷云盘接口返回无法解析：\(PanJson.truncate(text, max: 200))")
            }
            return SendOutcome(payload: obj, needsCaptcha: false, errorText: "")
        }
        throw PanApiError("迅雷云盘请求失败")
    }

    private func initAppCaptcha(action: String) async -> String? {
        let dev: String = lock.withLock {
            if XunleiProtocol.isIdentifier(_deviceId) { return _deviceId }
            if XunleiProtocol.isIdentifier(_appDeviceId) {
                _deviceId = _appDeviceId
                return _appDeviceId
            }
            let generated = XunleiProtocol.newIdentifier()
            _deviceId = generated
            _appDeviceId = generated
            return generated
        }
        let ts = XunleiProtocol.nowTimestamp()
        let body: [String: Any] = [
            "client_id": XunleiConstants.appClientId,
            "action": action,
            "device_id": dev,
            "redirect_uri": "xlaccsdk01://xunlei.com/callback?state=harbor",
            "meta": [
                "client_version": XunleiConstants.appVersion,
                "package_name": XunleiConstants.appPackageName,
                "timestamp": ts,
                "captcha_sign": XunleiProtocol.captchaSign(deviceId: dev, timestamp: ts),
                "user_id": resolveUserId(),
            ],
            "captcha_token": currentCaptchaToken,
        ]
        guard let url = URL(string: authBase + "/v1/shield/captcha/init") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue(XunleiConstants.appUa, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Accept")
        req.setValue(XunleiConstants.appClientId, forHTTPHeaderField: "X-Client-Id")
        req.setValue(dev, forHTTPHeaderField: "X-Device-Id")
        req.setValue(XunleiConstants.appVersion, forHTTPHeaderField: "X-Client-Version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = PanJson.serializeData(body)

        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = PanJson.deserialize(data)
            guard (200..<300).contains(code),
                  let token = PanJson.asString(PanJson.get(obj, "captcha_token")), !token.isEmpty else {
                let reason = PanJson.asString(PanJson.get(obj, "error_description"))
                    ?? PanJson.asString(PanJson.get(obj, "error")) ?? "HTTP \(code)"
                lock.withLock { _lastCaptchaError = reason }
                return nil
            }
            return token
        } catch {
            lock.withLock { _lastCaptchaError = error.localizedDescription }
            return nil
        }
    }

    public func isAppToken() -> Bool {
        resolveClientId() == XunleiConstants.appClientId
    }

    public func resolveClientId() -> String {
        lock.withLock {
            if !_clientId.isEmpty { return _clientId }
            let aud = XunleiProtocol.readJwtAudience(_panToken)
            _clientId = aud.isEmpty ? XunleiConstants.clientId : aud
            return _clientId
        }
    }

    private func resolveUserId() -> String {
        lock.withLock {
            if !_userId.isEmpty { return _userId }
            if let payload = XunleiProtocol.decodeJwtPayload(_panToken) {
                _userId = PanJson.asString(PanJson.get(payload, "sub"))
                    ?? PanJson.asString(PanJson.get(payload, "user_id")) ?? ""
            }
            return _userId
        }
    }

    public static func decodeJwtPayload(_ token: String) -> Any? {
        XunleiProtocol.decodeJwtPayload(token)
    }

    private func urlPathOf(_ url: String) -> String {
        URL(string: url)?.path ?? "/"
    }

    private func normalizeEntry(_ it: Any, recordDirectUrl: Bool = false) -> PanFileEntry {
        let kind = (PanJson.asString(PanJson.get(it, "kind")) ?? "").lowercased()
        let fid = PanJson.asString(PanJson.get(it, "id")) ?? PanJson.asString(PanJson.get(it, "file_id")) ?? ""
        if recordDirectUrl, !fid.isEmpty {
            let direct = PanJson.asString(PanJson.getPath(it, "link", "url"))
                ?? PanJson.asString(PanJson.get(it, "web_content_link"))
            if let direct, !direct.isEmpty {
                lock.withLock { shareDirectUrls[fid] = direct }
            }
        }
        return PanFileEntry(
            fid: fid,
            name: PanJson.asString(PanJson.get(it, "name")) ?? "",
            size: PanJson.asInt64(PanJson.get(it, "size")),
            isDir: kind == "drive#folder" || kind == "folder",
            token: fid,
            md5: Self.normalizeMd5OrNull(PanJson.asString(PanJson.get(it, "hash")))
        )
    }
}
