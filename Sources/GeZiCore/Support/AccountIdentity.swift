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

/// Credential policy helpers distinguishing token-based pans (Aliyun / Xunlei) from cookie-based pans (Quark / UC).
public enum CredentialPolicies {
    public static func isTokenKind(_ kind: PanKind) -> Bool {
        kind.isTokenBased
    }
}

/// Canonical cloud-account identity extraction, fingerprinting, and cross-pan contamination guards
/// (ported from upstream v2.4.5–v2.5.1 `AccountIdentity.cs`).
public enum AccountIdentity {
    private static let comparablePrefixes = ["aid:", "uid:", "pus:", "ctk:"]

    /// Extracts stable account ID (`sub` / `user_id` / `userId` / `domain_id`) from a stored credential string.
    public static func accountIdFrom(_ credential: String) -> String {
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if trimmed.hasPrefix("xlrec:") {
            let body = String(trimmed.dropFirst("xlrec:".count))
            if body.hasPrefix("{"), let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for k in ["user_id", "sub", "userId"] {
                    if let v = obj[k] as? String, !v.isEmpty { return v }
                    if let n = obj[k] as? NSNumber { return n.stringValue }
                }
            }
            let parts = body.split(separator: "|", omittingEmptySubsequences: false)
            if parts.count >= 3 {
                let sub = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sub.isEmpty { return sub }
            }
            return ""
        }

        let kv = CookieText.parse(trimmed)
        for key in ["user_id", "userId", "userid", "domain_id"] {
            if let v = kv.first(where: { $0.key.lowercased() == key.lowercased() })?.value, !v.isEmpty {
                return v
            }
        }
        return ""
    }

    /// Extracts device ID from `xlrec:` or cookie/kv credentials.
    public static func deviceIdFrom(_ credential: String) -> String {
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if trimmed.hasPrefix("xlrec:") {
            let body = String(trimmed.dropFirst("xlrec:".count))
            if body.hasPrefix("{"), let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for k in ["device_id", "deviceId"] {
                    if let v = obj[k] as? String, !v.isEmpty { return v }
                }
            }
            let parts = body.split(separator: "|", omittingEmptySubsequences: false)
            if parts.count >= 4 {
                let dev = String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !dev.isEmpty { return dev }
            }
            return ""
        }

        let kv = CookieText.parse(trimmed)
        for key in ["device_id", "deviceId", "aliyun_device_id"] {
            if let v = kv.first(where: { $0.key.lowercased() == key.lowercased() })?.value, !v.isEmpty {
                return v
            }
        }
        return ""
    }

    /// Builds a canonical account fingerprint in strict priority order:
    /// `aid:` (API accountId or embedded) > `uid:` (`__uid`) > `pus:` (`__pus`) > `ctk:` (`ctoken`) > `dev:` > `raw:`.
    public static func fingerprint(credential: String, accountId: String? = nil) -> String {
        if let aid = accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !aid.isEmpty {
            return "aid:\(aid)"
        }
        let embeddedAid = accountIdFrom(credential)
        if !embeddedAid.isEmpty {
            return "aid:\(embeddedAid)"
        }
        if let uid = CookieText.value(named: "__uid", in: credential), !uid.isEmpty {
            return "uid:\(uid)"
        }
        if let pus = CookieText.value(named: "__pus", in: credential), !pus.isEmpty {
            return "pus:\(pus)"
        }
        if let ctk = CookieText.value(named: "ctoken", in: credential), !ctk.isEmpty {
            return "ctk:\(ctk)"
        }
        let dev = deviceIdFrom(credential)
        if !dev.isEmpty {
            return "dev:\(dev)"
        }
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "raw:\(hex)"
    }

    /// Returns true ONLY when both fingerprints share the same stable reliable prefix (`aid:`, `uid:`, `pus:`, `ctk:`).
    /// Never treats `dev:` or `raw:` as cross-session comparable.
    public static func comparable(_ a: String?, _ b: String?) -> Bool {
        let lhs = (a ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = (b ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        for prefix in comparablePrefixes {
            if lhs.hasPrefix(prefix) && rhs.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    /// Convenience equality check using `comparable`: returns `true` when both are comparable AND identical.
    public static func isSameAccount(_ a: String?, _ b: String?) -> Bool {
        guard comparable(a, b) else { return false }
        return a?.trimmingCharacters(in: .whitespacesAndNewlines) == b?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects cross-pan avatar URL contamination (e.g., Xunlei avatar leaking onto Quark).
    public static func isAvatarFromOtherPan(kind: PanKind, url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let host = URL(string: trimmed)?.host?.lowercased() else {
            return false
        }
        let belongsQuark = host.hasSuffix("quark.cn")
        let belongsUc = host.hasSuffix("uc.cn") || host.hasSuffix("ucweb.com")
        let belongsAliyun = host.hasSuffix("alipan.com") || host.hasSuffix("aliyundrive.com")
        let belongsXunlei = host.hasSuffix("xunlei.com") || host.hasSuffix("sandai.net")

        switch kind {
        case .quark: return belongsUc || belongsAliyun || belongsXunlei
        case .uc: return belongsQuark || belongsAliyun || belongsXunlei
        case .aliyun: return belongsQuark || belongsUc || belongsXunlei
        case .xunlei: return belongsQuark || belongsUc || belongsAliyun
        }
    }

    /// Detects cross-pan fallback nickname contamination (e.g., `"UC网盘用户"` saved onto Quark).
    public static func isNickFromOtherPan(kind: PanKind, nick: String) -> Bool {
        let trimmed = nick.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let markers: [(PanKind, [String])] = [
            (.quark, ["夸克网盘用户", "夸克用户"]),
            (.uc, ["UC网盘用户", "UC用户"]),
            (.aliyun, ["阿里云盘用户", "阿里用户"]),
            (.xunlei, ["迅雷云盘用户", "迅雷用户"]),
        ]
        for (owner, names) in markers where owner != kind {
            if names.contains(where: { trimmed.caseInsensitiveCompare($0) == .orderedSame }) {
                return true
            }
        }
        return false
    }
}
