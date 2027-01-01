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

/// Xunlei Cloud Drive constants (Web + Android App protocols).
public enum XunleiConstants {
    public static let apiBase = "https://api-pan.xunlei.com"
    public static let authBase = "https://xluser-ssl.xunlei.com"
    public static let referer = "https://pan.xunlei.com/"
    public static let origin = "https://pan.xunlei.com"

    public static let apiUa =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    public static let desktopUa =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    public static let desktopSecChUa = "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\""
    public static let desktopSecChUaMobile = "?0"
    public static let desktopSecChUaPlatform = "\"Windows\""

    public static let clientVersion = "8.31.0.9726"
    public static let captchaTokenHeader = "x-captcha-token"
    public static let authorizationHeader = "Authorization"
    public static let pageSize = 100

    public static let shareRootPath = "/drive/v1/share"
    public static let shareDetailPath = "/drive/v1/share/detail"
    public static let shareRestorePath = "/drive/v1/share/restore"
    public static let filesPath = "/drive/v1/files"
    public static let batchDeletePath = "/drive/v1/files:batchDelete"
    public static let notTrashedFilter = #"{"trashed":{"eq":false}}"#
    public static let tempFolderName = "GeZi"

    public static let deviceIdParam = "device_id"
    public static let clientIdParam = "client_id"
    public static let clientId = "Xqp0kJBXWhwaTpB6"
    public static let webClientId = clientId

    public static let appClientId = "Xp6vsxz_7IYVw2BB"
    public static let appClientSecret = "Xp6vsy4tN9toTVdMSpomVdXpRmES"
    public static let appVersion = "8.31.0.9726"
    public static let appPackageName = "com.xunlei.downloadprovider"
    public static let deviceSignSalt = "4034a062aaa22f906fca4fefe9fb3a3021"
    public static let smsSdkVersion = "231500"
    public static let passwordSdkVersion = "513006"

    public static let appUa =
        "ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40 " +
        "deviceName/Xiaomi_M2004j7ac deviceModel/M2004J7AC OSVersion/12 " +
        "protocolVersion/301 platformVersion/10 sdkVersion/512000 " +
        "Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)"

    public static let captchaSalts: [String] = [
        "9uJNVj/wLmdwKrJaVj/omlQ",
        "Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf",
        "Eb+L7Ce+Ej48u",
        "jKY0",
        "ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd",
        "wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK",
        "gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O",
        "5IiCoM9B1/788ntB",
        "P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf",
        "+oK0AN",
    ]
}

/// Xunlei protocol helpers: 6-field `xlrec:at|rt|sub|dev|cap|appRt` records,
/// device ID normalization, JWT audience isolation, `deviceSign`, and 10-round MD5 `captchaSign`.
public enum XunleiProtocol {
    public static let recordPrefix = "xlrec:"

    public struct WebRecord: Equatable, Sendable {
        public let accessToken: String
        public let refreshToken: String
        public let sub: String
        public let deviceId: String
        public let captchaToken: String
        public let appRefreshToken: String

        public init(
            accessToken: String,
            refreshToken: String,
            sub: String,
            deviceId: String,
            captchaToken: String,
            appRefreshToken: String = ""
        ) {
            self.accessToken = accessToken
            self.refreshToken = refreshToken
            self.sub = sub
            self.deviceId = deviceId
            self.captchaToken = captchaToken
            self.appRefreshToken = appRefreshToken
        }
    }

    public static func isRecord(_ text: String) -> Bool {
        text.hasPrefix(recordPrefix)
    }

    /// Packs 5- or 6-field Xunlei credential record (`xlrec:at|rt|sub|dev|cap` or `xlrec:at|rt|sub|dev|cap|appRt`).
    public static func buildRecord(
        accessToken: String,
        refreshToken: String,
        sub: String,
        deviceId: String,
        captchaToken: String,
        appRefreshToken: String = ""
    ) -> String {
        func clean(_ v: String) -> String {
            v.replacingOccurrences(of: "|", with: "")
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .trimmingCharacters(in: .whitespaces)
        }
        let head = recordPrefix + [accessToken, refreshToken, sub, deviceId, captchaToken].map(clean).joined(separator: "|")
        let app = clean(appRefreshToken)
        return app.isEmpty ? head : "\(head)|\(app)"
    }

    /// Parses a 5- or 6-field `xlrec:` record; returns `nil` if `text` does not start with `xlrec:`.
    public static func tryParseRecord(_ text: String) -> WebRecord? {
        guard isRecord(text) else { return nil }
        let body = String(text.dropFirst(recordPrefix.count))
        let parts = body.components(separatedBy: "|")
        func at(_ i: Int) -> String { i < parts.count ? parts[i] : "" }
        return WebRecord(
            accessToken: at(0),
            refreshToken: at(1),
            sub: at(2),
            deviceId: at(3),
            captchaToken: at(4),
            appRefreshToken: at(5)
        )
    }

    /// Backward-compatible alias for `tryParseRecord(_:)`.
    public static func parseRecord(_ text: String) -> WebRecord? {
        tryParseRecord(text)
    }

    /// Strips `wdi10.` / `div101.` prefixes and normalizes to a 32-char lowercase hex device ID, or `nil` if invalid.
    public static func normalizeDeviceId(_ value: String?) -> String? {
        guard let value else { return nil }
        var d = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !d.isEmpty else { return nil }
        if d.lowercased().hasPrefix("wdi10.") {
            d = String(d.dropFirst("wdi10.".count))
        } else if d.lowercased().hasPrefix("div101.") {
            d = String(d.dropFirst("div101.".count))
        } else if let dot = d.firstIndex(of: "."), d.count > 32 {
            d = String(d[d.index(after: dot)...])
        }
        if d.count > 32 {
            d = String(d.prefix(32))
        }
        d = d.lowercased()
        return isIdentifier(d) ? d : nil
    }

    /// Normalizes Xunlei cookie `deviceid` (`div101.<64hex>` or `wdi10.<64hex>` -> first 32 chars after dot).
    public static func normalizeCookieDeviceId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if let strict = normalizeDeviceId(raw) {
            return strict
        }
        var d = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !d.isEmpty else { return nil }
        if let dot = d.firstIndex(of: "."), d.count > 32 {
            d = String(d[d.index(after: dot)...])
        }
        if d.count > 32 { d = String(d.prefix(32)) }
        return d.isEmpty ? nil : d
    }

    public static func newIdentifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func isIdentifier(_ value: String) -> Bool {
        guard value.count == 32 else { return false }
        return value.unicodeScalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x66)
        }
    }

    /// Decodes a JWT payload dictionary without signature verification.
    public static func decodeJwtPayload(_ token: String) -> Any? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 2 { b64 += "==" }
        else if rem == 3 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return PanJson.deserialize(data)
    }

    /// Extracts JWT `aud` (OAuth `client_id`), or `""` if not a JWT or missing `aud`.
    public static func readJwtAudience(_ token: String) -> String {
        guard let payload = decodeJwtPayload(token) else { return "" }
        if let aud = PanJson.asString(PanJson.get(payload, "aud")), !aud.isEmpty {
            return aud
        }
        if let arr = PanJson.asArray(PanJson.get(payload, "aud")),
           let first = arr.first,
           let aud = PanJson.asString(first), !aud.isEmpty {
            return aud
        }
        return ""
    }

    /// True when JWT `aud` matches Xunlei Web OAuth `client_id` (`Xqp0kJBXWhwaTpB6`).
    public static func isWebToken(_ token: String) -> Bool {
        readJwtAudience(token) == XunleiConstants.webClientId
    }

    /// True when JWT `aud` matches Xunlei Android App OAuth `client_id` (`Xp6vsxz_7IYVw2BB`).
    public static func isAppToken(_ token: String) -> Bool {
        readJwtAudience(token) == XunleiConstants.appClientId
    }

    /// `"div101." + deviceId + md5(sha1(deviceId + appPackageName + salt))` (fixed 71 chars for 32-hex deviceId).
    public static func deviceSign(deviceId: String) -> String {
        let inner = deviceId + XunleiConstants.appPackageName + XunleiConstants.deviceSignSalt
        let sha1Hex = sha1(inner)
        return "div101.\(deviceId)\(md5(sha1Hex))"
    }

    /// 10-round chained MD5 signature prefixed with `"1."`.
    public static func captchaSign(deviceId: String, timestamp: String) -> String {
        var digest = XunleiConstants.appClientId + XunleiConstants.appVersion
            + XunleiConstants.appPackageName + deviceId + timestamp
        for salt in XunleiConstants.captchaSalts {
            digest = md5(digest + salt)
        }
        return "1.\(digest)"
    }

    public static func peerId(for deviceId: String) -> String {
        md5("gezi-peer:\(deviceId)")
    }

    public static func nowTimestamp() -> String {
        String(Int64(Date().timeIntervalSince1970 * 1000))
    }

    public static func baseBody(deviceId: String, sdkVersion: String, creditKey: String = "") -> [String: Any] {
        [
            "protocolVersion": "301",
            "sequenceNo": String(Int.random(in: 10_000_000...99_999_999)),
            "platformVersion": "10",
            "isCompressed": "0",
            "appid": "40",
            "clientVersion": XunleiConstants.appVersion,
            "peerID": peerId(for: deviceId),
            "appName": "ANDROID-" + XunleiConstants.appPackageName,
            "sdkVersion": sdkVersion,
            "devicesign": deviceSign(deviceId: deviceId),
            "netWorkType": "WIFI",
            "providerName": "NONE",
            "deviceModel": "M2004J7AC",
            "deviceName": "Xiaomi_M2004j7ac",
            "OSVersion": "12",
            "creditkey": creditKey,
            "hl": "zh-CN",
        ]
    }

    public static func sha1(_ text: String) -> String {
        let dig = Insecure.SHA1.hash(data: Data(text.utf8))
        return dig.map { String(format: "%02x", $0) }.joined()
    }

    public static func md5(_ text: String) -> String {
        let dig = Insecure.MD5.hash(data: Data(text.utf8))
        return dig.map { String(format: "%02x", $0) }.joined()
    }

    /// Parses JavaScript `Date.parse`-compatible Xunlei `expires_at` strings
    /// (both ISO8601 and `Sun Nov 15 2026 13:06:05 GMT+0800 (中国标准时间)`).
    public static func parseJsExpiresAt(_ raw: String?) -> Date? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }

        if let paren = s.firstIndex(of: "("), s.hasSuffix(")") {
            s = String(s[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        s = s.replacingOccurrences(of: "GMT+", with: "+").replacingOccurrences(of: "GMT-", with: "-")
        if s.hasSuffix("GMT") {
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespaces) + " +0000"
        }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["EEE MMM dd yyyy HH:mm:ss Z", "MMM dd yyyy HH:mm:ss Z", "yyyy-MM-dd HH:mm:ss Z"] {
            df.dateFormat = fmt
            if let d = df.date(from: s) { return d }
        }
        return nil
    }
}
