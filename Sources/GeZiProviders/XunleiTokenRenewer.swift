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
import GeZiCore

/// Parameters for a Xunlei OAuth token renewal request.
public struct XunleiRefreshRequest: Sendable {
    public var panToken: String
    public var appRefreshToken: String
    public var webRefreshToken: String
    public var appDeviceId: String
    public var webDeviceId: String
    public var authBase: String
    /// `true` = force Web OAuth; `false` = force App OAuth; `nil` = infer strictly from `panToken` JWT `aud`.
    public var preferWeb: Bool?

    public init(
        panToken: String = "",
        appRefreshToken: String = "",
        webRefreshToken: String = "",
        appDeviceId: String = "",
        webDeviceId: String = "",
        authBase: String = "",
        preferWeb: Bool? = nil
    ) {
        self.panToken = panToken
        self.appRefreshToken = appRefreshToken
        self.webRefreshToken = webRefreshToken
        self.appDeviceId = appDeviceId
        self.webDeviceId = webDeviceId
        self.authBase = authBase
        self.preferWeb = preferWeb
    }
}

/// Result of a Xunlei OAuth renewal attempt.
public struct XunleiRefreshOutcome: Equatable, Sendable {
    public var ok: Bool
    public var fromWeb: Bool
    public var accessToken: String
    public var refreshToken: String
    public var deviceId: String
    public var error: String
    /// True when the auth server explicitly rejected the refresh token (HTTP 400 / `invalid_grant`).
    public var isHardRejected: Bool
    public var httpStatus: Int?

    public init(
        ok: Bool,
        fromWeb: Bool = false,
        accessToken: String = "",
        refreshToken: String = "",
        deviceId: String = "",
        error: String = "",
        isHardRejected: Bool = false,
        httpStatus: Int? = nil
    ) {
        self.ok = ok
        self.fromWeb = fromWeb
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.deviceId = deviceId
        self.error = error
        self.isHardRejected = isHardRejected
        self.httpStatus = httpStatus
    }

    public static func fail(_ error: String, isHardRejected: Bool = false, httpStatus: Int? = nil) -> XunleiRefreshOutcome {
        XunleiRefreshOutcome(ok: false, error: error, isHardRejected: isHardRejected, httpStatus: httpStatus)
    }
}

/// Process-wide single-flight coordinator for Xunlei `refresh_token` renewal.
/// - Caches successful renewals for 30 minutes and failures for 10 seconds keyed by SHA-256 of `(authBase, web/app, refreshToken)`.
/// - Enforces strict JWT `aud` OAuth isolation: web tokens only refresh via Web OAuth (`webRefreshToken` + `webDeviceId`),
///   and app tokens only refresh via App OAuth (`appRefreshToken` + `appDeviceId`) — never mixed.
/// - Distinguishes hard auth rejection (HTTP 400 / `invalid_grant`) from transient network/5xx errors.
public actor XunleiTokenRenewer {
    public static let shared = XunleiTokenRenewer()

    private struct CacheEntry {
        let outcome: XunleiRefreshOutcome
        let expiresAt: Date
    }

    private static let successTtl: TimeInterval = 30 * 60
    private static let failureTtl: TimeInterval = 10

    private var cache: [String: CacheEntry] = [:]
    private var inFlight: [String: Task<XunleiRefreshOutcome, Never>] = [:]

    public func resetCache() {
        cache.removeAll()
    }

    public func renew(_ req: XunleiRefreshRequest) async -> XunleiRefreshOutcome {
        let now = Date()
        prune(now: now)

        var preferWeb = req.preferWeb
        if preferWeb == nil {
            if XunleiProtocol.isWebToken(req.panToken) {
                preferWeb = true
            } else if XunleiProtocol.isAppToken(req.panToken) {
                preferWeb = false
            }
        }

        // Strict OAuth client isolation when JWT `aud` is known.
        var candidates: [(web: Bool, refreshToken: String)] = []
        if let web = preferWeb {
            if web {
                if !req.webRefreshToken.isEmpty {
                    candidates.append((true, req.webRefreshToken))
                }
            } else {
                if !req.appRefreshToken.isEmpty {
                    candidates.append((false, req.appRefreshToken))
                }
            }
        } else {
            if !req.appRefreshToken.isEmpty {
                candidates.append((false, req.appRefreshToken))
            }
            if !req.webRefreshToken.isEmpty {
                candidates.append((true, req.webRefreshToken))
            }
        }

        if candidates.isEmpty {
            if let web = preferWeb {
                return .fail(
                    web ? "缺少网页登录刷新令牌，请重新扫码登录" : "缺少账号登录刷新令牌，请重新登录",
                    isHardRejected: true
                )
            }
            return .fail("缺少 refresh_token，请重新登录", isHardRejected: true)
        }

        var lastFailure = XunleiRefreshOutcome.fail("刷新迅雷令牌失败")
        for candidate in candidates {
            let key = Self.cacheKey(authBase: req.authBase, web: candidate.web, token: candidate.refreshToken)
            if let hit = cache[key], hit.expiresAt > Date() {
                if hit.outcome.ok {
                    return hit.outcome
                }
                lastFailure = hit.outcome
                continue
            }

            let outcome: XunleiRefreshOutcome
            if let existing = inFlight[key] {
                outcome = await existing.value
            } else {
                let task = Task<XunleiRefreshOutcome, Never> {
                    await Self.performOne(req: req, web: candidate.web, refreshToken: candidate.refreshToken)
                }
                inFlight[key] = task
                outcome = await task.value
                inFlight.removeValue(forKey: key)

                let ttl = outcome.ok ? Self.successTtl : Self.failureTtl
                cache[key] = CacheEntry(outcome: outcome, expiresAt: Date().addingTimeInterval(ttl))
            }

            if outcome.ok {
                return outcome
            }
            lastFailure = outcome
        }

        return lastFailure
    }

    private static func performOne(
        req: XunleiRefreshRequest,
        web: Bool,
        refreshToken: String
    ) async -> XunleiRefreshOutcome {
        let authBase = req.authBase.isEmpty ? nil : req.authBase
        let appDev = XunleiProtocol.isIdentifier(req.appDeviceId) ? req.appDeviceId : nil
        let svc = XunleiLoginService(deviceId: appDev, authBase: authBase)

        let res: XunleiLoginService.LoginResult?
        if web {
            res = await svc.refreshWebToken(refreshToken, webDeviceId: req.webDeviceId)
        } else {
            res = await svc.refreshAppToken(refreshToken)
        }

        guard let res, res.ok, !res.accessToken.isEmpty else {
            let why = svc.lastError.isEmpty
                ? (web ? "网页登录刷新令牌续期失败" : "账号登录刷新令牌续期失败")
                : svc.lastError
            let status = svc.lastHttpStatus > 0 ? svc.lastHttpStatus : nil
            return .fail(why, isHardRejected: svc.lastErrorIsHardRejected, httpStatus: status)
        }

        let resolvedDevice: String
        if web {
            resolvedDevice = XunleiProtocol.normalizeDeviceId(req.webDeviceId) ?? req.webDeviceId
        } else {
            resolvedDevice = svc.deviceId
        }

        return XunleiRefreshOutcome(
            ok: true,
            fromWeb: web,
            accessToken: res.accessToken,
            refreshToken: res.refreshToken.isEmpty ? refreshToken : res.refreshToken,
            deviceId: resolvedDevice
        )
    }

    private func prune(now: Date) {
        guard !cache.isEmpty else { return }
        cache = cache.filter { $0.value.expiresAt > now }
    }

    public static func cacheKey(authBase: String, web: Bool, token: String) -> String {
        let base = authBase.isEmpty
            ? XunleiConstants.authBase
            : authBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let raw = "\(base)|\(web ? "w" : "a")|\(token)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
