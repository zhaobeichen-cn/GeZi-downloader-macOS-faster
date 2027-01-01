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

/// Helpers for choosing the best download link, tracking `savedFid` for resume reuse,
/// and resolving cleanup target IDs without prematurely deleting reused files.
public enum LinkPick {
    public static func firstUsable(_ links: [DownloadLink]) -> DownloadLink? {
        links.first { !$0.downloadUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Returns the file ID suitable for `getOwnDownloadLinks` on resume/link-refresh.
    public static func savedFidOf(storedFileId: String?, storedId: String?, storedIdIsFolder: Bool) -> String? {
        if let sf = storedFileId?.trimmingCharacters(in: .whitespacesAndNewlines), !sf.isEmpty {
            return sf
        }
        if !storedIdIsFolder, let s = storedId?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        return nil
    }

    /// Returns the temporary ID to record in the cleanup journal (never returns `reusedStoredId`).
    public static func cleanupIdOf(storedId: String?, storedFileId: String?, reusedStoredId: String?) -> String? {
        if let s = storedId?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        if let reused = reusedStoredId?.trimmingCharacters(in: .whitespacesAndNewlines), !reused.isEmpty {
            return nil
        }
        if let sf = storedFileId?.trimmingCharacters(in: .whitespacesAndNewlines), !sf.isEmpty {
            return sf
        }
        return nil
    }
}

/// Account-scoped in-memory direct-link cache that automatically evicts entries with `< 60s` remaining lifetime.
public final class LinkCache: @unchecked Sendable {
    public static let maxEntries = 4096
    public static let minRemainingSeconds: Int64 = 60

    private struct Entry {
        let link: DownloadLink
        let cachedAt: Int64
        let expiresUnix: Int64
    }

    private let lock = NSLock()
    private var store: [String: Entry] = [:]

    public init() {}

    public func get(accountTag: String, key: String, nowUnix: Int64 = Int64(Date().timeIntervalSince1970)) -> DownloadLink? {
        let fullKey = "\(accountTag)|\(key)"
        lock.lock()
        defer { lock.unlock() }
        guard let entry = store[fullKey] else { return nil }
        if entry.expiresUnix > 0 && (entry.expiresUnix - nowUnix) < Self.minRemainingSeconds {
            store.removeValue(forKey: fullKey)
            return nil
        }
        // Without explicit expiry, expire after 10 minutes
        if entry.expiresUnix == 0 && (nowUnix - entry.cachedAt) > 600 {
            store.removeValue(forKey: fullKey)
            return nil
        }
        return entry.link
    }

    public func set(accountTag: String, key: String, link: DownloadLink, nowUnix: Int64 = Int64(Date().timeIntervalSince1970)) {
        let fullKey = "\(accountTag)|\(key)"
        let exp = link.urlExpiresUnix > 0 ? link.urlExpiresUnix : LinkQuality.expiresUnix(link.downloadUrl)
        lock.lock()
        defer { lock.unlock() }
        if store.count >= Self.maxEntries {
            store.removeAll(keepingCapacity: true)
        }
        store[fullKey] = Entry(link: link, cachedAt: nowUnix, expiresUnix: exp)
    }

    public func invalidate(accountTag: String, key: String) {
        lock.lock()
        store.removeValue(forKey: "\(accountTag)|\(key)")
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        store.removeAll()
        lock.unlock()
    }
}

/// Encrypted direct-link + request-header snapshot persisted in `.geziresume` and `pending.json`
/// so resume can succeed even if link re-fetching fails temporarily.
/// Hard invariant: NEVER returns plaintext if `SecretProtector` fails to encrypt.
public enum LinkSnapshot {
    public struct Payload: Equatable, Sendable {
        public let url: String
        public let cookie: String
        public let referer: String
        public let userAgent: String
        public let origin: String

        public init(url: String, cookie: String = "", referer: String = "", userAgent: String = "", origin: String = "") {
            self.url = url
            self.cookie = cookie
            self.referer = referer
            self.userAgent = userAgent
            self.origin = origin
        }

        public func toHeaders() -> [String: String] {
            var h: [String: String] = [:]
            if !cookie.isEmpty { h["Cookie"] = cookie }
            if !referer.isEmpty { h["Referer"] = referer }
            if !userAgent.isEmpty { h["User-Agent"] = userAgent }
            if !origin.isEmpty { h["Origin"] = origin }
            return h
        }
    }

    public static func pack(
        url: String,
        cookie: String = "",
        referer: String = "",
        userAgent: String = "",
        origin: String = ""
    ) -> String {
        let trimmedUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUrl.isEmpty else { return "" }
        let fields = [trimmedUrl, cookie, referer, userAgent, origin]
            .map { Data($0.utf8).base64EncodedString() }
            .joined(separator: "\n")
        let enc = SecretProtector.protect(fields)
        guard SecretProtector.isProtected(enc) else {
            return ""
        }
        return enc
    }

    public static func pack(url: String, headers: [String: String]) -> String {
        func find(_ name: String) -> String {
            headers.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value ?? ""
        }
        return pack(
            url: url,
            cookie: find("Cookie"),
            referer: find("Referer"),
            userAgent: find("User-Agent"),
            origin: find("Origin")
        )
    }

    public static func unpack(_ stored: String?) -> Payload? {
        guard let stored, !stored.isEmpty, SecretProtector.isProtected(stored) else { return nil }
        let plain = SecretProtector.unprotect(stored)
        guard !plain.isEmpty else { return nil }
        let parts = plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 5 else { return nil }
        func dec(_ b64: String) -> String {
            guard !b64.isEmpty, let d = Data(base64Encoded: b64) else { return "" }
            return String(data: d, encoding: .utf8) ?? ""
        }
        let url = dec(parts[0])
        guard !url.isEmpty else { return nil }
        return Payload(
            url: url,
            cookie: dec(parts[1]),
            referer: dec(parts[2]),
            userAgent: dec(parts[3]),
            origin: dec(parts[4])
        )
    }
}
