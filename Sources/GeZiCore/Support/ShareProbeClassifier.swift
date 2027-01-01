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

/// Tri-state classifier for share probe & parse errors (ported from upstream `ShareProbeClassifier.cs`).
/// Strictly separates confirmed dead shares (`.invalid`) from passcode errors, login issues,
/// and transient network/WAF/rate-limit errors (`.unknown`) so valid shares are never mis-marked dead.
public enum ShareProbeClassifier {
    public static func classify(
        httpStatus: Int? = nil,
        bizCode: String? = nil,
        message: String? = nil,
        error: Error? = nil
    ) -> ShareProbeResult {
        if let passErr = error as? PasscodeRequiredError {
            return ShareProbeResult(
                status: .unknown,
                reason: passErr.message,
                reasonKind: passErr.isWrongPasscode ? .passcodeWrong : .passcodeRequired
            )
        }

        let apiErr = error as? PanApiError
        let status = httpStatus ?? apiErr?.httpStatus
        let code = (bizCode ?? apiErr?.code ?? "").lowercased()
        let msg = (message ?? apiErr?.message ?? error?.localizedDescription ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Passcode error vs missing passcode (NEVER .invalid)
        if looksPasscodeWrong(msg) {
            return ShareProbeResult(status: .unknown, reason: msg.isEmpty ? "提取码错误" : msg, reasonKind: .passcodeWrong)
        }
        if looksPasscodeRequired(msg) || code == "41008" {
            return ShareProbeResult(status: .unknown, reason: msg.isEmpty ? "需要提取码" : msg, reasonKind: .passcodeRequired)
        }

        // 2. Account / login issue (NEVER .invalid)
        if looksLikeAccountIssue(msg) || status == 401 {
            return ShareProbeResult(status: .unknown, reason: msg.isEmpty ? "需要登录或凭证已失效" : msg, reasonKind: .loginRequired)
        }

        // 3. Confirmed invalid share by explicit wording / known dead share code
        if looksInvalidByWording(msg) || isConfirmedInvalidCode(code) {
            return ShareProbeResult(status: .invalid, reason: msg.isEmpty ? "分享链接已失效" : msg, reasonKind: .invalidShare)
        }

        // 4. Transient network / WAF / rate-limit / 5xx (NEVER .invalid)
        if isTransient(httpStatus: status, message: msg, error: error) {
            return ShareProbeResult(status: .unknown, reason: msg.isEmpty ? "服务暂时不可用，请稍后重试" : msg, reasonKind: .temporarilyUnavailable)
        }

        return ShareProbeResult(
            status: .unknown,
            reason: msg.isEmpty ? "暂时无法确认分享状态" : msg,
            reasonKind: .temporarilyUnavailable
        )
    }

    public static func from(error: Error) -> ShareProbeResult {
        classify(error: error)
    }

    public static func looksPasscodeError(_ message: String) -> Bool {
        looksPasscodeWrong(message)
    }

    public static func looksPasscodeWrong(_ message: String) -> Bool {
        let lower = message.lowercased()
        let mentionsPass = containsAny(lower, ["提取码", "提取碼", "访问码", "訪問碼", "分享码", "passcode", "pass_code", "pwd", "password"])
        guard mentionsPass else { return false }
        let missingMarker = containsAny(lower, ["需要", "请输入", "未填", "缺少", "required", "missing", "empty", "need"])
        if missingMarker { return false }
        return containsAny(lower, ["错误", "不对", "不正确", "无效", "不匹配", "incorrect", "wrong", "mismatch", "invalid", "error"])
    }

    public static func looksPasscodeRequired(_ message: String) -> Bool {
        let lower = message.lowercased()
        let mentionsPass = containsAny(lower, ["提取码", "提取碼", "访问码", "訪問碼", "passcode", "pass_code", "pwd", "password"])
        guard mentionsPass else { return false }
        return containsAny(lower, ["需要", "请输入", "未填", "缺少", "required", "missing", "empty", "need"])
    }

    public static func looksLikeAccountIssue(_ message: String) -> Bool {
        let lower = message.lowercased()
        return containsAny(lower, [
            "未登录", "请先登录", "重新登录", "登录已过期", "登录失效", "账号失效",
            "凭证", "授权失效", "unauthorized", "invalid_grant", "refresh_token",
            "access_token", "session expired", "need login", "not login",
        ])
    }

    public static func looksInvalidByWording(_ message: String) -> Bool {
        guard !message.isEmpty else { return false }
        if looksLikeAccountIssue(message) || looksPasscodeWrong(message) || looksPasscodeRequired(message) {
            return false
        }
        let lower = message.lowercased()
        return containsAny(lower, [
            "已失效", "链接失效", "分享失效", "失效了", "已取消", "取消分享",
            "分享不存在", "文件不存在", "资源不存在", "不存在", "已删除", "违规",
            "sensitive_resource", "sharelink.notfound", "sharelink.cancelled",
            "sharelink.expired", "sharelink.forbidden", "share not found",
            "not found", "not exist", "deleted", "expired share", "invalid share",
        ])
    }

    public static func isTransient(httpStatus: Int? = nil, message: String = "", error: Error? = nil) -> Bool {
        if let s = httpStatus {
            if s == 408 || s == 412 || s == 429 || s == 403 || (500...599).contains(s) {
                return true
            }
        }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                 .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed, .cancelled:
                return true
            default:
                break
            }
        }
        let lower = message.lowercased()
        return containsAny(lower, [
            "超时", "timeout", "timed out", "限流", "频繁", "too many", "rate limit",
            "网络", "network", "connection", "502", "503", "504", "429", "412", "验证", "captcha",
        ])
    }

    private static func isConfirmedInvalidCode(_ code: String) -> Bool {
        guard !code.isEmpty else { return false }
        let deadCodes = [
            "41004", "41006", "41010", "41011",
            "sharelink.notfound", "sharelink.cancelled", "sharelink.expired",
            "sharelink.forbidden", "sensitive_resource", "not_found",
        ]
        return deadCodes.contains(where: { code.contains($0) })
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }
}
