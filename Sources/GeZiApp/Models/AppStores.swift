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
import GeZiDownloadEngine

public enum CloseBehavior: String, Codable, CaseIterable, Identifiable {
    case ask = "ask"
    case minimizeToTray = "tray"
    case quit = "quit"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .ask: return "每次询问"
        case .minimizeToTray: return "最小化到菜单栏（后台继续下载）"
        case .quit: return "直接退出"
        }
    }
}

/// Manual disk media override (Auto / SSD / HDD).
public enum DiskMediaOverride: Int, Codable, CaseIterable, Identifiable, Sendable {
    case auto = 0
    case ssd = 1
    case hdd = 2

    public var id: Int { rawValue }

    public static func normalize(_ raw: Int) -> DiskMediaOverride {
        DiskMediaOverride(rawValue: raw) ?? .auto
    }

    public var displayName: String {
        switch self {
        case .auto: return "自动检测"
        case .ssd: return "固态硬盘 (SSD)"
        case .hdd: return "机械硬盘 (HDD)"
        }
    }

    public var forcedDiskKind: DiskMediaKind? {
        switch self {
        case .auto: return nil
        case .ssd: return .ssd
        case .hdd: return .hdd
        }
    }
}

/// Application data directory (`~/Library/Application Support/GeZi`).
public enum AppStorageDir {
    public static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gezi")
        let dir = base.appendingPathComponent("GeZi", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var defaultDownloadDir: String {
        let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        return dl.appendingPathComponent("GeZi", isDirectory: true).path
    }
}

/// User settings persisted atomically as JSON with all credentials encrypted via `SecretProtector`.
/// Uses explicit `decodeIfPresent` backward-compatible decoding so v2.4.4 `settings.json` upgrades seamlessly
/// without losing existing logins or preferences.
public struct AppSettings: Codable, Equatable {
    public static let currentConfigVersion = 1

    public var configVersion: Int = AppSettings.currentConfigVersion
    public var speedTierRaw: Int = SpeedTier.standard.rawValue
    public var threadsQuark: Int = 512
    public var threadsUc: Int = 256
    public var threadsAliyun: Int = 64
    public var threadsXunlei: Int = 8
    public var concurrentTasks: Int = 3
    public var hddMaxConcurrency: Int = DiskConnBudget.defaultHddCap
    public var useSystemProxy: Bool = false

    // v2.5.1 engine & protocol settings
    public var protocolQuark: Int = PanProtocolMode.auto.rawValue
    public var protocolUc: Int = PanProtocolMode.auto.rawValue
    public var protocolAliyun: Int = PanProtocolMode.auto.rawValue
    public var protocolXunlei: Int = PanProtocolMode.auto.rawValue
    public var diskMediaOverrideRaw: Int = DiskMediaOverride.auto.rawValue
    public var maxTotalSpeedKBps: Int = 0
    public var memoryBufferMB: Int = 0
    public var logVerbose: Bool = false

    public var downloadDir: String = AppStorageDir.defaultDownloadDir
    public var autoCleanTransfer: Bool = true
    public var strictVerify: Bool = false

    public var closeBehavior: CloseBehavior = .minimizeToTray
    public var clipboardMonitor: Bool = true
    public var preventSleepWhileDownloading: Bool = true
    public var themeMode: ThemeMode = .system
    public var customPlayerPath: String = ""

    public var lastBrowsePanRaw: Int = PanKind.quark.rawValue

    // Update cache
    public var lastUpdateCheckAt: Date? = nil
    public var cachedLatestTag: String = ""
    public var ignoredVersionTag: String = ""

    // Credentials (encrypted on disk via SecretProtector, plaintext in memory)
    public var quarkCookie: String = ""
    public var ucCookie: String = ""
    public var aliyunRefreshToken: String = ""
    public var aliyunAccessToken: String = ""
    public var aliyunDeviceId: String = ""
    public var aliyunDevicePrivateKey: String = ""
    public var aliyunUserId: String = ""
    public var aliyunAccountProfiles: [String: String] = [:]
    public var aliyunRenewFailedTicks: Int64 = 0

    public var xunleiPanToken: String = ""
    public var xunleiRefreshToken: String = ""
    public var xunleiWebRefreshToken: String = ""
    public var xunleiWebSub: String = ""
    public var xunleiDeviceId: String = ""
    public var xunleiWebDeviceId: String = ""
    public var xunleiCaptchaToken: String = ""
    public var xunleiRenewFailedTicks: Int64 = 0
    public var xunleiRefreshFailStreak: Int = 0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configVersion = try c.decodeIfPresent(Int.self, forKey: .configVersion) ?? 0
        speedTierRaw = try c.decodeIfPresent(Int.self, forKey: .speedTierRaw) ?? SpeedTier.standard.rawValue
        threadsQuark = try c.decodeIfPresent(Int.self, forKey: .threadsQuark) ?? 512
        threadsUc = try c.decodeIfPresent(Int.self, forKey: .threadsUc) ?? 256
        threadsAliyun = try c.decodeIfPresent(Int.self, forKey: .threadsAliyun) ?? 64
        threadsXunlei = try c.decodeIfPresent(Int.self, forKey: .threadsXunlei) ?? 8
        concurrentTasks = try c.decodeIfPresent(Int.self, forKey: .concurrentTasks) ?? 3
        hddMaxConcurrency = try c.decodeIfPresent(Int.self, forKey: .hddMaxConcurrency) ?? DiskConnBudget.defaultHddCap
        useSystemProxy = try c.decodeIfPresent(Bool.self, forKey: .useSystemProxy) ?? false

        protocolQuark = try c.decodeIfPresent(Int.self, forKey: .protocolQuark) ?? PanProtocolMode.auto.rawValue
        protocolUc = try c.decodeIfPresent(Int.self, forKey: .protocolUc) ?? PanProtocolMode.auto.rawValue
        protocolAliyun = try c.decodeIfPresent(Int.self, forKey: .protocolAliyun) ?? PanProtocolMode.auto.rawValue
        protocolXunlei = try c.decodeIfPresent(Int.self, forKey: .protocolXunlei) ?? PanProtocolMode.auto.rawValue
        diskMediaOverrideRaw = try c.decodeIfPresent(Int.self, forKey: .diskMediaOverrideRaw) ?? DiskMediaOverride.auto.rawValue
        maxTotalSpeedKBps = try c.decodeIfPresent(Int.self, forKey: .maxTotalSpeedKBps) ?? 0
        memoryBufferMB = try c.decodeIfPresent(Int.self, forKey: .memoryBufferMB) ?? 0
        logVerbose = try c.decodeIfPresent(Bool.self, forKey: .logVerbose) ?? false

        downloadDir = try c.decodeIfPresent(String.self, forKey: .downloadDir) ?? AppStorageDir.defaultDownloadDir
        autoCleanTransfer = try c.decodeIfPresent(Bool.self, forKey: .autoCleanTransfer) ?? true
        strictVerify = try c.decodeIfPresent(Bool.self, forKey: .strictVerify) ?? false

        closeBehavior = try c.decodeIfPresent(CloseBehavior.self, forKey: .closeBehavior) ?? .minimizeToTray
        clipboardMonitor = try c.decodeIfPresent(Bool.self, forKey: .clipboardMonitor) ?? true
        preventSleepWhileDownloading = try c.decodeIfPresent(Bool.self, forKey: .preventSleepWhileDownloading) ?? true
        themeMode = try c.decodeIfPresent(ThemeMode.self, forKey: .themeMode) ?? .system
        customPlayerPath = try c.decodeIfPresent(String.self, forKey: .customPlayerPath) ?? ""

        lastBrowsePanRaw = try c.decodeIfPresent(Int.self, forKey: .lastBrowsePanRaw) ?? PanKind.quark.rawValue

        lastUpdateCheckAt = try c.decodeIfPresent(Date.self, forKey: .lastUpdateCheckAt)
        cachedLatestTag = try c.decodeIfPresent(String.self, forKey: .cachedLatestTag) ?? ""
        ignoredVersionTag = try c.decodeIfPresent(String.self, forKey: .ignoredVersionTag) ?? ""

        quarkCookie = try c.decodeIfPresent(String.self, forKey: .quarkCookie) ?? ""
        ucCookie = try c.decodeIfPresent(String.self, forKey: .ucCookie) ?? ""
        aliyunRefreshToken = try c.decodeIfPresent(String.self, forKey: .aliyunRefreshToken) ?? ""
        aliyunAccessToken = try c.decodeIfPresent(String.self, forKey: .aliyunAccessToken) ?? ""
        aliyunDeviceId = try c.decodeIfPresent(String.self, forKey: .aliyunDeviceId) ?? ""
        aliyunDevicePrivateKey = try c.decodeIfPresent(String.self, forKey: .aliyunDevicePrivateKey) ?? ""
        aliyunUserId = try c.decodeIfPresent(String.self, forKey: .aliyunUserId) ?? ""
        aliyunAccountProfiles = try c.decodeIfPresent([String: String].self, forKey: .aliyunAccountProfiles) ?? [:]
        aliyunRenewFailedTicks = try c.decodeIfPresent(Int64.self, forKey: .aliyunRenewFailedTicks) ?? 0

        xunleiPanToken = try c.decodeIfPresent(String.self, forKey: .xunleiPanToken) ?? ""
        xunleiRefreshToken = try c.decodeIfPresent(String.self, forKey: .xunleiRefreshToken) ?? ""
        xunleiWebRefreshToken = try c.decodeIfPresent(String.self, forKey: .xunleiWebRefreshToken) ?? ""
        xunleiWebSub = try c.decodeIfPresent(String.self, forKey: .xunleiWebSub) ?? ""
        xunleiDeviceId = try c.decodeIfPresent(String.self, forKey: .xunleiDeviceId) ?? ""
        xunleiWebDeviceId = try c.decodeIfPresent(String.self, forKey: .xunleiWebDeviceId) ?? ""
        xunleiCaptchaToken = try c.decodeIfPresent(String.self, forKey: .xunleiCaptchaToken) ?? ""
        xunleiRenewFailedTicks = try c.decodeIfPresent(Int64.self, forKey: .xunleiRenewFailedTicks) ?? 0
        xunleiRefreshFailStreak = try c.decodeIfPresent(Int.self, forKey: .xunleiRefreshFailStreak) ?? 0

        // One-time migration from v2.4.4 defaults (configVersion == 0)
        if configVersion < 1 {
            if threadsXunlei == 16 { threadsXunlei = 8 }
            if hddMaxConcurrency == 128 { hddMaxConcurrency = DiskConnBudget.defaultHddCap }
            let cap = SpeedTier.normalize(speedTierRaw).ceiling
            threadsQuark = min(threadsQuark, cap)
            threadsUc = min(threadsUc, cap)
            threadsAliyun = min(threadsAliyun, cap)
            threadsXunlei = min(threadsXunlei, cap)
            configVersion = Self.currentConfigVersion
        }
    }

    public var speedTier: SpeedTier {
        get { SpeedTier.normalize(speedTierRaw) }
        set {
            speedTierRaw = newValue.rawValue
            threadsQuark = newValue.clamp(threadsQuark)
            threadsUc = newValue.clamp(threadsUc)
            threadsAliyun = newValue.clamp(threadsAliyun)
            threadsXunlei = newValue.clamp(threadsXunlei)
        }
    }

    public var diskMediaOverride: DiskMediaOverride {
        get { DiskMediaOverride.normalize(diskMediaOverrideRaw) }
        set { diskMediaOverrideRaw = newValue.rawValue }
    }

    public func protocolMode(for kind: PanKind) -> PanProtocolMode {
        switch kind {
        case .quark: return PanProtocolMode.normalize(protocolQuark)
        case .uc: return PanProtocolMode.normalize(protocolUc)
        case .aliyun: return PanProtocolMode.normalize(protocolAliyun)
        case .xunlei: return PanProtocolMode.normalize(protocolXunlei)
        }
    }

    public mutating func setProtocolMode(_ mode: PanProtocolMode, for kind: PanKind) {
        switch kind {
        case .quark: protocolQuark = mode.rawValue
        case .uc: protocolUc = mode.rawValue
        case .aliyun: protocolAliyun = mode.rawValue
        case .xunlei: protocolXunlei = mode.rawValue
        }
    }

    public var allProtocolModes: [PanKind: PanProtocolMode] {
        [
            .quark: protocolMode(for: .quark),
            .uc: protocolMode(for: .uc),
            .aliyun: protocolMode(for: .aliyun),
            .xunlei: protocolMode(for: .xunlei),
        ]
    }

    public func threads(for kind: PanKind) -> Int {
        let raw: Int
        switch kind {
        case .quark: raw = threadsQuark > 0 ? threadsQuark : kind.defaultConcurrency
        case .uc: raw = threadsUc > 0 ? threadsUc : kind.defaultConcurrency
        case .aliyun: raw = threadsAliyun > 0 ? threadsAliyun : kind.defaultConcurrency
        case .xunlei: raw = threadsXunlei > 0 ? threadsXunlei : kind.defaultConcurrency
        }
        return speedTier.clamp(max(1, raw))
    }

    public mutating func setThreads(_ value: Int, for kind: PanKind) {
        let clamped = speedTier.clamp(max(1, value))
        switch kind {
        case .quark: threadsQuark = clamped
        case .uc: threadsUc = clamped
        case .aliyun: threadsAliyun = clamped
        case .xunlei: threadsXunlei = clamped
        }
    }

    public func hasCredential(for kind: PanKind) -> Bool {
        switch kind {
        case .quark: return !quarkCookie.isEmpty
        case .uc: return !ucCookie.isEmpty
        case .aliyun: return !aliyunRefreshToken.isEmpty || !aliyunAccessToken.isEmpty
        case .xunlei: return !xunleiPanToken.isEmpty
        }
    }

    public func accountFingerprint(for kind: PanKind) -> String {
        switch kind {
        case .quark:
            return AccountIdentity.fingerprint(credential: quarkCookie)
        case .uc:
            return AccountIdentity.fingerprint(credential: ucCookie)
        case .aliyun:
            let cred = aliyunRefreshToken.isEmpty ? aliyunAccessToken : aliyunRefreshToken
            return AccountIdentity.fingerprint(
                credential: aliyunDeviceId.isEmpty ? cred : "device_id=\(aliyunDeviceId); \(cred)",
                accountId: aliyunUserId.isEmpty ? nil : aliyunUserId
            )
        case .xunlei:
            let rec = "xlrec:\(xunleiPanToken)|\(xunleiWebRefreshToken)|\(xunleiWebSub)|\(xunleiWebDeviceId)|\(xunleiCaptchaToken)|\(xunleiRefreshToken)"
            return AccountIdentity.fingerprint(
                credential: rec,
                accountId: xunleiWebSub.isEmpty ? nil : xunleiWebSub
            )
        }
    }

    private static var fileURL: URL {
        AppStorageDir.root.appendingPathComponent("settings.json")
    }

    public static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: fileURL),
              var s = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        s.quarkCookie = SecretProtector.unprotect(s.quarkCookie)
        s.ucCookie = SecretProtector.unprotect(s.ucCookie)
        s.aliyunRefreshToken = SecretProtector.unprotect(s.aliyunRefreshToken)
        s.aliyunAccessToken = SecretProtector.unprotect(s.aliyunAccessToken)
        s.aliyunDevicePrivateKey = SecretProtector.unprotect(s.aliyunDevicePrivateKey)
        s.xunleiPanToken = SecretProtector.unprotect(s.xunleiPanToken)
        s.xunleiRefreshToken = SecretProtector.unprotect(s.xunleiRefreshToken)
        s.xunleiWebRefreshToken = SecretProtector.unprotect(s.xunleiWebRefreshToken)
        s.xunleiCaptchaToken = SecretProtector.unprotect(s.xunleiCaptchaToken)
        return s
    }

    public func save() {
        var copy = self
        copy.quarkCookie = SecretProtector.protect(copy.quarkCookie)
        copy.ucCookie = SecretProtector.protect(copy.ucCookie)
        copy.aliyunRefreshToken = SecretProtector.protect(copy.aliyunRefreshToken)
        copy.aliyunAccessToken = SecretProtector.protect(copy.aliyunAccessToken)
        copy.aliyunDevicePrivateKey = SecretProtector.protect(copy.aliyunDevicePrivateKey)
        copy.xunleiPanToken = SecretProtector.protect(copy.xunleiPanToken)
        copy.xunleiRefreshToken = SecretProtector.protect(copy.xunleiRefreshToken)
        copy.xunleiWebRefreshToken = SecretProtector.protect(copy.xunleiWebRefreshToken)
        copy.xunleiCaptchaToken = SecretProtector.protect(copy.xunleiCaptchaToken)
        if let data = try? JSONEncoder().encode(copy) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }
}

/// Multi-account profile isolated per `PanKind`, keyed by real `accountId` / `AccountIdentity`.
public struct AccountProfile: Codable, Identifiable, Equatable {
    public var id: UUID = UUID()
    public var panKind: PanKind
    public var accountId: String = ""
    public var nickname: String
    public var remark: String = ""
    public var avatarUrl: String = ""
    public var credential: String
    public var extraToken: String = ""       // e.g. Aliyun accessToken or Xunlei web/app refreshToken
    public var deviceId: String = ""
    public var devicePrivateKey: String = ""
    public var isPrimary: Bool = false
    public var healthState: AccountHealthState = .active
    public var savedAt: Date = Date()

    public init(
        id: UUID = UUID(),
        panKind: PanKind,
        accountId: String = "",
        nickname: String,
        remark: String = "",
        avatarUrl: String = "",
        credential: String,
        extraToken: String = "",
        deviceId: String = "",
        devicePrivateKey: String = "",
        isPrimary: Bool = false,
        healthState: AccountHealthState = .active,
        savedAt: Date = Date()
    ) {
        self.id = id
        self.panKind = panKind
        self.accountId = accountId
        self.nickname = nickname
        self.remark = remark
        self.avatarUrl = avatarUrl
        self.credential = credential
        self.extraToken = extraToken
        self.deviceId = deviceId
        self.devicePrivateKey = devicePrivateKey
        self.isPrimary = isPrimary
        self.healthState = healthState
        self.savedAt = savedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        panKind = try c.decode(PanKind.self, forKey: .panKind)
        accountId = try c.decodeIfPresent(String.self, forKey: .accountId) ?? ""
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? "\(panKind.displayName)用户"
        remark = try c.decodeIfPresent(String.self, forKey: .remark) ?? ""
        avatarUrl = try c.decodeIfPresent(String.self, forKey: .avatarUrl) ?? ""
        credential = try c.decodeIfPresent(String.self, forKey: .credential) ?? ""
        extraToken = try c.decodeIfPresent(String.self, forKey: .extraToken) ?? ""
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        devicePrivateKey = try c.decodeIfPresent(String.self, forKey: .devicePrivateKey) ?? ""
        isPrimary = try c.decodeIfPresent(Bool.self, forKey: .isPrimary) ?? false
        healthState = try c.decodeIfPresent(AccountHealthState.self, forKey: .healthState) ?? .active
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
    }

    public var identityFingerprint: String {
        AccountIdentity.fingerprint(credential: credential, accountId: accountId.isEmpty ? nil : accountId)
    }
}

public enum AccountStore {
    private static var fileURL: URL { AppStorageDir.root.appendingPathComponent("accounts.json") }

    public static func loadWithStatus() -> (profiles: [AccountProfile], loadedCleanly: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            return ([], false)
        }
        guard let data = try? Data(contentsOf: fileURL),
              var list = try? JSONDecoder().decode([AccountProfile].self, from: data) else {
            return ([], false)
        }
        for i in list.indices {
            list[i].credential = SecretProtector.unprotect(list[i].credential)
            list[i].extraToken = SecretProtector.unprotect(list[i].extraToken)
            list[i].devicePrivateKey = SecretProtector.unprotect(list[i].devicePrivateKey)
            if AccountIdentity.isAvatarFromOtherPan(kind: list[i].panKind, url: list[i].avatarUrl) {
                list[i].avatarUrl = ""
            }
            if AccountIdentity.isNickFromOtherPan(kind: list[i].panKind, nick: list[i].nickname) {
                list[i].nickname = "\(list[i].panKind.displayName)用户"
            }
        }
        list = dedupeAll(list)
        return (list, true)
    }

    public static func load() -> [AccountProfile] {
        loadWithStatus().profiles
    }

    /// Merges duplicate profiles belonging to the same real cloud account (preserving remark & avatar)
    /// and ensures each pan with accounts has exactly one primary entry.
    public static func dedupeAll(_ input: [AccountProfile]) -> [AccountProfile] {
        var result: [AccountProfile] = []
        for kind in PanKind.allCases {
            let group = input.filter { $0.panKind == kind }
            var merged: [AccountProfile] = []
            for item in group {
                let fp = item.identityFingerprint
                if let idx = merged.firstIndex(where: { existing in
                    let efp = existing.identityFingerprint
                    if AccountIdentity.isSameAccount(efp, fp) { return true }
                    if !existing.accountId.isEmpty && existing.accountId == item.accountId { return true }
                    if existing.accountId.isEmpty && item.accountId.isEmpty && !efp.isEmpty && efp == fp { return true }
                    return false
                }) {
                    var winner = merged[idx]
                    var loser = item
                    // Winner priority: non-empty accountId > isPrimary > latest savedAt
                    let itemWins =
                        (winner.accountId.isEmpty && !item.accountId.isEmpty)
                        || (winner.accountId.isEmpty == item.accountId.isEmpty && !winner.isPrimary && item.isPrimary)
                        || (winner.accountId.isEmpty == item.accountId.isEmpty && winner.isPrimary == item.isPrimary && item.savedAt > winner.savedAt)
                    if itemWins {
                        swap(&winner, &loser)
                    }
                    if winner.remark.isEmpty && !loser.remark.isEmpty { winner.remark = loser.remark }
                    if winner.avatarUrl.isEmpty && !loser.avatarUrl.isEmpty { winner.avatarUrl = loser.avatarUrl }
                    if winner.accountId.isEmpty && !loser.accountId.isEmpty { winner.accountId = loser.accountId }
                    if loser.isPrimary { winner.isPrimary = true }
                    merged[idx] = winner
                } else {
                    merged.append(item)
                }
            }
            if !merged.isEmpty {
                let primaryCount = merged.filter(\.isPrimary).count
                if primaryCount == 0 {
                    if let bestIdx = merged.indices.max(by: { merged[$0].savedAt < merged[$1].savedAt }) {
                        merged[bestIdx].isPrimary = true
                    }
                } else if primaryCount > 1 {
                    var keptOne = false
                    for i in merged.indices where merged[i].isPrimary {
                        if !keptOne { keptOne = true } else { merged[i].isPrimary = false }
                    }
                }
                result.append(contentsOf: merged.sorted { ($0.isPrimary ? 1 : 0, $0.savedAt) > ($1.isPrimary ? 1 : 0, $1.savedAt) })
            }
        }
        return result
    }

    public static func save(_ list: [AccountProfile]) {
        var enc = dedupeAll(list)
        for i in enc.indices {
            enc[i].credential = SecretProtector.protect(enc[i].credential)
            enc[i].extraToken = SecretProtector.protect(enc[i].extraToken)
            enc[i].devicePrivateKey = SecretProtector.protect(enc[i].devicePrivateKey)
        }
        if let data = try? JSONEncoder().encode(enc) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Parse history item with custom inline-editable name, cached validity probe, and dirty-data sanitization.
public struct HistoryEntry: Codable, Identifiable, Equatable {
    public static let currentValidityVersion = 2

    public var id: UUID = UUID()
    public var shareRef: PanShareRef
    public var title: String
    public var parsedAt: Date = Date()
    public var probeStatus: ShareProbeStatus = .unknown
    public var probeCheckedAt: Date? = nil
    public var validityVersion: Int = HistoryEntry.currentValidityVersion

    public init(shareRef: PanShareRef, title: String) {
        self.shareRef = shareRef
        self.title = title
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        shareRef = try c.decode(PanShareRef.self, forKey: .shareRef)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? shareRef.shareId
        parsedAt = try c.decodeIfPresent(Date.self, forKey: .parsedAt) ?? Date()
        probeStatus = try c.decodeIfPresent(ShareProbeStatus.self, forKey: .probeStatus) ?? .unknown
        probeCheckedAt = try c.decodeIfPresent(Date.self, forKey: .probeCheckedAt)
        validityVersion = try c.decodeIfPresent(Int.self, forKey: .validityVersion) ?? 0
    }
}

public enum HistoryStore {
    private static var fileURL: URL { AppStorageDir.root.appendingPathComponent("history.json") }

    public static func load() -> [HistoryEntry] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else {
            return []
        }
        let cleaned = sanitize(list)
        if cleaned != list {
            save(cleaned)
        }
        return cleaned
    }

    public static func sanitize(_ list: [HistoryEntry]) -> [HistoryEntry] {
        var seen = Set<String>()
        var out: [HistoryEntry] = []
        for var item in list {
            item.shareRef = sanitizeShareRef(item.shareRef)
            guard !item.shareRef.shareId.isEmpty else { continue }
            if item.validityVersion < HistoryEntry.currentValidityVersion {
                if item.probeStatus == .invalid {
                    item.probeStatus = .unknown
                    item.probeCheckedAt = nil
                }
                item.validityVersion = HistoryEntry.currentValidityVersion
            }
            let key = "\(item.shareRef.kind.rawValue)|\(item.shareRef.shareId)"
            if seen.insert(key).inserted {
                out.append(item)
            }
        }
        return out
    }

    public static func save(_ list: [HistoryEntry]) {
        if let data = try? JSONEncoder().encode(Array(list.prefix(200))) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Favorite share or single file item (up to 200 items, atomic persistence, inline rename, link validity).
public struct FavoriteItem: Codable, Identifiable, Equatable {
    public static let currentValidityVersion = 2

    public var id: UUID = UUID()
    public var title: String
    public var shareRef: PanShareRef
    public var targetEntry: PanFileEntry? // nil = whole share, non-nil = specific file/folder
    public var createdAt: Date = Date()
    public var probeStatus: ShareProbeStatus = .unknown
    public var probeCheckedAt: Date? = nil
    public var validityVersion: Int = FavoriteItem.currentValidityVersion

    public init(title: String, shareRef: PanShareRef, targetEntry: PanFileEntry? = nil) {
        self.title = title
        self.shareRef = shareRef
        self.targetEntry = targetEntry
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        shareRef = try c.decode(PanShareRef.self, forKey: .shareRef)
        targetEntry = try c.decodeIfPresent(PanFileEntry.self, forKey: .targetEntry)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        probeStatus = try c.decodeIfPresent(ShareProbeStatus.self, forKey: .probeStatus) ?? .unknown
        probeCheckedAt = try c.decodeIfPresent(Date.self, forKey: .probeCheckedAt)
        validityVersion = try c.decodeIfPresent(Int.self, forKey: .validityVersion) ?? 0
    }
}

public enum FavoriteStore {
    public static let maxItems = 200
    private static var fileURL: URL { AppStorageDir.root.appendingPathComponent("favorites.json") }

    public static func load() -> [FavoriteItem] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([FavoriteItem].self, from: data) else {
            return []
        }
        let cleaned = sanitize(list)
        if cleaned != list {
            save(cleaned)
        }
        return cleaned
    }

    public static func sanitize(_ list: [FavoriteItem]) -> [FavoriteItem] {
        var seen = Set<String>()
        var out: [FavoriteItem] = []
        for var item in list {
            item.shareRef = sanitizeShareRef(item.shareRef)
            guard !item.shareRef.shareId.isEmpty else { continue }
            if item.validityVersion < FavoriteItem.currentValidityVersion {
                if item.probeStatus == .invalid {
                    item.probeStatus = .unknown
                    item.probeCheckedAt = nil
                }
                item.validityVersion = FavoriteItem.currentValidityVersion
            }
            let isFile = item.targetEntry != nil ? "1" : "0"
            let relDir = item.targetEntry?.relativePath ?? ""
            let name = item.targetEntry?.name ?? ""
            let key = "\(item.shareRef.kind.rawValue)|\(item.shareRef.shareId)|\(isFile)|\(relDir)|\(name)"
            if seen.insert(key).inserted {
                out.append(item)
            }
        }
        return out
    }

    public static func save(_ list: [FavoriteItem]) {
        if let data = try? JSONEncoder().encode(Array(list.prefix(maxItems))) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

private func sanitizeShareRef(_ ref: PanShareRef) -> PanShareRef {
    var copy = ref
    var sid = copy.shareId.trimmingCharacters(in: .whitespacesAndNewlines)
    if let httpRange = sid.range(of: "http", options: .caseInsensitive) {
        sid = String(sid[..<httpRange.lowerBound])
    }
    if let ws = sid.firstIndex(where: { $0.isWhitespace }) {
        sid = String(sid[..<ws])
    }
    copy.shareId = sid
    return copy
}

/// Persisted unfinished download task for cross-session resume dialog & "未完成" badge.
public struct PendingTaskRecord: Codable, Identifiable, Equatable {
    public var id: UUID = UUID()
    public var panKind: PanKind
    public var accountFingerprint: String
    public var accountId: String = ""
    public var fileName: String
    public var destinationPath: String
    public var fileEntry: PanFileEntry
    public var shareRef: PanShareRef?
    public var isTransferFree: Bool
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var taskGroupId: String = ""
    public var taskGroupName: String = ""
    public var resumeHint: String = ""
    public var savedFid: String? = nil
    public var linkSnapshot: String = ""
    public var savedAt: Date = Date()

    public init(
        id: UUID = UUID(),
        panKind: PanKind,
        accountFingerprint: String,
        accountId: String = "",
        fileName: String,
        destinationPath: String,
        fileEntry: PanFileEntry,
        shareRef: PanShareRef?,
        isTransferFree: Bool,
        downloadedBytes: Int64,
        totalBytes: Int64,
        taskGroupId: String = "",
        taskGroupName: String = "",
        resumeHint: String = "",
        savedFid: String? = nil,
        linkSnapshot: String = "",
        savedAt: Date = Date()
    ) {
        self.id = id
        self.panKind = panKind
        self.accountFingerprint = accountFingerprint
        self.accountId = accountId
        self.fileName = fileName
        self.destinationPath = destinationPath
        self.fileEntry = fileEntry
        self.shareRef = shareRef
        self.isTransferFree = isTransferFree
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.taskGroupId = taskGroupId
        self.taskGroupName = taskGroupName
        self.resumeHint = resumeHint
        self.savedFid = savedFid
        self.linkSnapshot = linkSnapshot
        self.savedAt = savedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        panKind = try c.decode(PanKind.self, forKey: .panKind)
        accountFingerprint = try c.decodeIfPresent(String.self, forKey: .accountFingerprint) ?? ""
        accountId = try c.decodeIfPresent(String.self, forKey: .accountId) ?? ""
        fileName = try c.decode(String.self, forKey: .fileName)
        destinationPath = try c.decode(String.self, forKey: .destinationPath)
        fileEntry = try c.decode(PanFileEntry.self, forKey: .fileEntry)
        shareRef = try c.decodeIfPresent(PanShareRef.self, forKey: .shareRef)
        isTransferFree = try c.decodeIfPresent(Bool.self, forKey: .isTransferFree) ?? false
        downloadedBytes = try c.decodeIfPresent(Int64.self, forKey: .downloadedBytes) ?? 0
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
        taskGroupId = try c.decodeIfPresent(String.self, forKey: .taskGroupId) ?? ""
        taskGroupName = try c.decodeIfPresent(String.self, forKey: .taskGroupName) ?? ""
        resumeHint = try c.decodeIfPresent(String.self, forKey: .resumeHint) ?? ""
        savedFid = try c.decodeIfPresent(String.self, forKey: .savedFid)
        linkSnapshot = try c.decodeIfPresent(String.self, forKey: .linkSnapshot) ?? ""
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
    }
}

public enum PendingStore {
    private static var fileURL: URL { AppStorageDir.root.appendingPathComponent("pending.json") }

    public static func load() -> [PendingTaskRecord] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([PendingTaskRecord].self, from: data) else {
            return []
        }
        return list
    }

    public static func save(_ list: [PendingTaskRecord]) {
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Completed download history item.
public struct CompletedRecord: Codable, Identifiable, Equatable {
    public var id: UUID = UUID()
    public var panKind: PanKind
    public var fileName: String
    public var destinationPath: String
    public var totalBytes: Int64
    public var peakBps: Int64
    public var completedAt: Date = Date()
}

public enum CompletedStore {
    private static var fileURL: URL { AppStorageDir.root.appendingPathComponent("completed.json") }

    public static func load() -> [CompletedRecord] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([CompletedRecord].self, from: data) else {
            return []
        }
        return list
    }

    public static func save(_ list: [CompletedRecord]) {
        if let data = try? JSONEncoder().encode(Array(list.prefix(300))) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Risk Advisor samples store.
public enum AdvisorStore {
    private static var fileURL: URL { AppStorageDir.root.appendingPathComponent("advisor.json") }

    public static func load() -> [AdvisorSample] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([AdvisorSample].self, from: data) else {
            return []
        }
        return list
    }

    public static func save(_ list: [AdvisorSample]) {
        if let data = try? JSONEncoder().encode(Array(list.suffix(200))) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Deduplicated redacted log entry with Simple vs Detailed visibility tag.
public struct LogEntry: Identifiable, Equatable {
    public let id = UUID()
    public let timestamp: Date
    public let message: String
    public let isDetail: Bool
    public var repeatCount: Int = 1

    public init(timestamp: Date, message: String, isDetail: Bool = false, repeatCount: Int = 1) {
        self.timestamp = timestamp
        self.message = message
        self.isDetail = isDetail
        self.repeatCount = repeatCount
    }
}

/// Live observable download task row model (includes v2.5.1 `.waitingLink` state).
public enum TaskRunState: String, Equatable {
    case waitingLink = "等待取链"
    case queued = "排队中"
    case preparing = "准备中"
    case downloading = "下载中"
    case paused = "已暂停"
    case completed = "已完成"
    case failed = "失败"
    case cancelled = "已取消"
    case skipped = "已跳过"
}

@MainActor
public final class DownloadTaskItem: ObservableObject, Identifiable {
    public let id: UUID
    public let panKind: PanKind
    public let accountFingerprint: String
    public let accountId: String
    public let fileEntry: PanFileEntry
    public let shareRef: PanShareRef?
    public let isTransferFree: Bool
    public let destinationPath: String
    public let taskGroupId: String
    public let taskGroupName: String

    @Published public var fileName: String
    @Published public var state: TaskRunState = .waitingLink
    @Published public var isPlaceholder: Bool = false
    @Published public var phaseText: String = ""
    @Published public var protocolLabel: String = ""
    @Published public var downloadedBytes: Int64 = 0
    @Published public var totalBytes: Int64
    @Published public var speedBps: Double = 0
    @Published public var displaySpeedBps: Double = 0
    @Published public var peakSpeedBps: Int64 = 0
    @Published public var activeConnections: Int = 0
    @Published public var targetConnections: Int = 0
    @Published public var laneProgress: [Double] = []
    @Published public var statusDetail: String = ""
    @Published public var deletePending: Bool = false

    public var storedId: String? = nil
    public var storedFileId: String? = nil
    public var storedIdIsFolder: Bool = false
    public var reusedStoredId: String? = nil
    public var savedFid: String? = nil
    public var linkSnapshot: String = ""
    public var lastProgressAt: Date = Date()
    public var failedAt: Date? = nil
    public var pauseRequested: Bool = false
    public var activeDownloader: FusionDownloader? = nil

    public init(
        id: UUID = UUID(),
        panKind: PanKind,
        accountFingerprint: String,
        accountId: String = "",
        fileEntry: PanFileEntry,
        shareRef: PanShareRef?,
        isTransferFree: Bool,
        destinationPath: String,
        targetConnections: Int,
        taskGroupId: String = "",
        taskGroupName: String = "",
        isPlaceholder: Bool = false
    ) {
        self.id = id
        self.panKind = panKind
        self.accountFingerprint = accountFingerprint
        self.accountId = accountId
        self.fileEntry = fileEntry
        self.shareRef = shareRef
        self.isTransferFree = isTransferFree
        self.destinationPath = destinationPath
        self.taskGroupId = taskGroupId
        self.taskGroupName = taskGroupName
        self.fileName = fileEntry.name
        self.totalBytes = fileEntry.size
        self.targetConnections = targetConnections
        self.isPlaceholder = isPlaceholder
        self.state = isPlaceholder ? .waitingLink : .queued
    }

    public var displayStatusText: String {
        if deletePending { return "正在删除…" }
        if state == .waitingLink {
            return phaseText.isEmpty ? TaskRunState.waitingLink.rawValue : phaseText
        }
        if state == .downloading && !phaseText.isEmpty {
            return phaseText
        }
        return state.rawValue
    }

    public func attachResolvedDownload(targetConnections: Int, totalBytes: Int64) {
        self.isPlaceholder = false
        self.phaseText = ""
        self.targetConnections = targetConnections
        if totalBytes > 0 { self.totalBytes = totalBytes }
        if self.state == .waitingLink {
            self.state = .queued
        }
    }

    public func resetOnCompletion(total: Int64, peak: Int64, verifyDetail: String) {
        self.isPlaceholder = false
        self.phaseText = ""
        self.downloadedBytes = total
        if total > 0 { self.totalBytes = total }
        self.peakSpeedBps = max(self.peakSpeedBps, peak)
        self.speedBps = 0
        self.displaySpeedBps = 0
        self.activeConnections = 0
        self.laneProgress = []
        self.failedAt = nil
        self.state = .completed
        self.statusDetail = verifyDetail
    }

    public var progressFraction: Double {
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        if state == .completed { return 1.0 }
        return min(0.999, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }

    public var isPlayableMedia: Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ["mp4", "mkv", "mov", "m4v", "avi", "flv", "webm", "ts", "mp3", "flac", "m4a"].contains(ext)
    }

    public func toPendingRecord() -> PendingTaskRecord {
        PendingTaskRecord(
            panKind: panKind,
            accountFingerprint: accountFingerprint,
            accountId: accountId,
            fileName: fileName,
            destinationPath: destinationPath,
            fileEntry: fileEntry,
            shareRef: shareRef,
            isTransferFree: isTransferFree,
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
            taskGroupId: taskGroupId,
            taskGroupName: taskGroupName,
            resumeHint: statusDetail,
            savedFid: savedFid,
            linkSnapshot: linkSnapshot
        )
    }
}
