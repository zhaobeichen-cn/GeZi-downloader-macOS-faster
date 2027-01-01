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

/// Unified runtime authentication state for a cloud drive provider.
/// Only `.expired` justifies auto-renewal or marking credentials expired; `.unknown` keeps credentials intact.
public enum PanLoginState: Int, Codable, Equatable, Sendable {
    case unknown = 0
    case valid = 1
    case expired = 2
}

/// Fine-grained failure cause backing a `PanLoginState` classification.
public enum PanLoginFailure: Int, Codable, Equatable, Sendable {
    case none = 0
    case captcha = 1
    case timeout = 2
    case network = 3
    case rateLimited = 4
    case risk412 = 5
    case forbidden403 = 6
    case server5xx = 7
    case unauthorized401 = 8
    case invalidGrant = 9
    case explicitExpired = 10
}

public struct PanLoginVerdict: Equatable, Sendable {
    public let state: PanLoginState
    public let failure: PanLoginFailure
    public let message: String

    public init(state: PanLoginState, failure: PanLoginFailure, message: String = "") {
        self.state = state
        self.failure = failure
        self.message = message
    }
}

/// Classifies HTTP / business / transport errors into `.unknown` (keep credential) vs `.expired` (needs renew/re-login).
public enum PanLoginClassifier {
    public static func classify(
        httpStatus: Int? = nil,
        bizCode: String? = nil,
        message: String? = nil,
        error: Error? = nil
    ) -> PanLoginVerdict {
        let apiErr = error as? PanApiError
        let status = httpStatus ?? apiErr?.httpStatus
        let code = (bizCode ?? apiErr?.code ?? "").lowercased()
        let msg = (message ?? apiErr?.message ?? error?.localizedDescription ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = msg.lowercased()

        // 1. Captcha / verification required -> .unknown
        if lower.contains("captcha") || lower.contains("验证码") || lower.contains("人机验证") || code.contains("captcha") {
            return PanLoginVerdict(state: .unknown, failure: .captcha, message: msg)
        }

        // 2. Timeout / cancel -> .unknown
        if error is CancellationError {
            return PanLoginVerdict(state: .unknown, failure: .timeout, message: msg)
        }
        if let urlErr = error as? URLError {
            if urlErr.code == .timedOut || urlErr.code == .cancelled {
                return PanLoginVerdict(state: .unknown, failure: .timeout, message: msg)
            }
            return PanLoginVerdict(state: .unknown, failure: .network, message: msg)
        }
        if lower.contains("超时") || lower.contains("timeout") || lower.contains("timed out") {
            return PanLoginVerdict(state: .unknown, failure: .timeout, message: msg)
        }

        // 3. Network / DNS / TLS -> .unknown
        if lower.contains("网络") || lower.contains("dns") || lower.contains("tls") || lower.contains("ssl") || lower.contains("connection") {
            return PanLoginVerdict(state: .unknown, failure: .network, message: msg)
        }

        // 4. HTTP 429 / rate limit -> .unknown
        if status == 429 || lower.contains("rate limit") || lower.contains("too many") || lower.contains("限流") || lower.contains("请求过于频繁") {
            return PanLoginVerdict(state: .unknown, failure: .rateLimited, message: msg)
        }

        // 5. HTTP 401 -> .expired
        if status == 401 {
            return PanLoginVerdict(state: .expired, failure: .unauthorized401, message: msg)
        }

        // 6. HTTP 412 (Quark/UC WAF/risk) -> .unknown
        if status == 412 || code == "412" {
            return PanLoginVerdict(state: .unknown, failure: .risk412, message: msg)
        }

        // 7. HTTP 403 -> .unknown
        if status == 403 {
            return PanLoginVerdict(state: .unknown, failure: .forbidden403, message: msg)
        }

        // 8. HTTP 5xx -> .unknown
        if let s = status, (500...599).contains(s) {
            return PanLoginVerdict(state: .unknown, failure: .server5xx, message: msg)
        }

        // 9. Business 401 / invalid_grant / RefreshToken invalid -> .expired
        if code == "401" || code.contains("invalid_grant") || code.contains("invalidparameter.refreshtoken")
            || lower.contains("invalid_grant") || lower.contains("invalidparameter.refreshtoken")
            || lower.contains("unauthenticated") || lower.contains("unauthorized") {
            return PanLoginVerdict(state: .expired, failure: .invalidGrant, message: msg)
        }

        // 10. Explicit expiry wording -> .expired; ambiguous -> .unknown
        let explicitExpiredMarkers = [
            "登录已过期", "登录失效", "凭证已过期", "凭证失效", "令牌已过期", "令牌失效",
            "refresh_token 已过期", "refresh_token 可能已过期", "请重新登录", "未登录", "token expired",
            "session expired", "auth expired", "need login", "not login",
        ]
        if explicitExpiredMarkers.contains(where: { lower.contains($0) }) {
            return PanLoginVerdict(state: .expired, failure: .explicitExpired, message: msg)
        }

        return PanLoginVerdict(state: .unknown, failure: .none, message: msg)
    }
}

/// Guards authenticated operations while leaving guest/share-parse paths accessible.
public enum PanLoginGuard {
    public static func requireLogin(kind: PanKind, isLoggedIn: Bool, action: String) throws {
        guard isLoggedIn else {
            throw PanApiError("\(kind.displayName)尚未登录，无法执行\(action)，请先登录账号。", code: "LOGIN_REQUIRED", httpStatus: 401)
        }
    }
}
