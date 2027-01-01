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
import SwiftUI
import AppKit
import Combine
import GeZiCore
import GeZiProviders
import GeZiDownloadEngine

public enum NavTab: Int, CaseIterable, Identifiable {
    case download = 0
    case tasks = 1
    case settings = 2
    case login = 3
    case about = 4

    public var id: Int { rawValue }
    public var title: String {
        switch self {
        case .download: return "下载"
        case .tasks: return "任务"
        case .settings: return "设置"
        case .login: return "登录"
        case .about: return "关于"
        }
    }
    public var iconName: String {
        switch self {
        case .download: return "arrow.down.circle"
        case .tasks: return "bolt.horizontal.circle"
        case .settings: return "gearshape"
        case .login: return "person.crop.circle"
        case .about: return "questionmark.circle"
        }
    }
}

public enum BrowseMode: Int, CaseIterable {
    case shareLink = 0
    case myDrive = 1
}

public enum TaskFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case active = "进行中"
    case failed = "失败"
    case completed = "已完成"
    public var id: String { rawValue }
}

public struct AccountStatus: Equatable {
    public var isLoggedIn: Bool = false
    public var isValidating: Bool = false
    public var needsRenewal: Bool = false
    public var loginState: PanLoginState = .unknown
    public var accountId: String = ""
    public var nickname: String = ""
    public var avatarUrl: String = ""
    public var space: PanSpaceInfo = PanSpaceInfo()
    public var errorText: String = ""
}

public struct BreadcrumbItem: Identifiable, Equatable {
    public let id: String
    public let name: String
}

public struct ToastMessage: Equatable {
    public enum Level { case info, success, warning, error }
    public let id = UUID()
    public let text: String
    public let level: Level
}

/// Structured Dynamic Island presentation state (replaces raw fixed-duration toast).
public struct IslandState: Equatable {
    public enum Mode: Equatable {
        case notice(text: String, level: ToastMessage.Level)
        case queued(files: Int, totalBytes: Int64)
        case stage(text: String)
        case updateProgress(version: String, percent: Double, speedBps: Double, phase: String)
        case updateDone(path: String, fileName: String)
    }

    public let id = UUID()
    public let mode: Mode

    public init(mode: Mode) {
        self.mode = mode
    }
}

public struct DriveNavState: Equatable {
    public var currentFid: String
    public var breadcrumbs: [BreadcrumbItem]
    public var accountFingerprint: String
}

public struct ShareNavSnapshot: Equatable {
    public var shareRef: PanShareRef?
    public var entries: [PanFileEntry]
    public var breadcrumbs: [BreadcrumbItem]
    public var selectedIds: Set<String>
    public var errorText: String
}

/// Serializes concurrent link refreshes for the same `fid|dest` so N chunks never trigger N duplicate transfers.
private actor LinkRefreshSerializer {
    private var inFlight: [String: Task<DownloadLink, Error>] = [:]

    func run(key: String, operation: @escaping @Sendable () async throws -> DownloadLink) async throws -> DownloadLink {
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task<DownloadLink, Error> {
            try await operation()
        }
        inFlight[key] = task
        defer { inFlight.removeValue(forKey: key) }
        return try await task.value
    }
}

@MainActor
public final class AppState: ObservableObject {
    public static let pendingRowBatchSize = 40
    private static let updateThrottleSeconds: TimeInterval = 600 // 10 min (v2.5.1)
    private static let quotaCacheSeconds: TimeInterval = 300     // 5 min (v2.5.0)
    private static let renewPersistentCooldownSeconds: TimeInterval = 600
    private static let renewMemoryDebounceSeconds: TimeInterval = 30

    // Navigation & overlays
    @Published public var selectedTab: NavTab = .download
    @Published public var browseMode: BrowseMode = .shareLink
    @Published public var browsePan: PanKind = .quark
    @Published public var taskFilter: TaskFilter = .all
    @Published public var showHistoryDrawer: Bool = false
    @Published public var showFavoritesDrawer: Bool = false
    @Published public var showPendingSheet: Bool = false
    @Published public var showCompletedSheet: Bool = false
    @Published public var showLogDrawer: Bool = false
    @Published public var showUpdateSheet: Bool = false
    @Published public var latestRelease: GitHubRelease? = nil
    @Published public var hasUnseenUpdate: Bool = false
    @Published public var updateCheckInlineStatus: String = ""
    @Published public var updateDownload: UpdateDownloadState? = nil

    // Dynamic Island & Toast
    @Published public var island: IslandState? = nil
    @Published public var toast: ToastMessage? = nil

    // Renewal sheet trigger (for visible Aliyun web renewal when silent HTTP refresh fails)
    @Published public var renewalWebLoginRequest: RenewalWebRequest? = nil

    // Settings & persisted collections
    @Published public var settings: AppSettings {
        didSet {
            applyRuntimeSettings(oldValue: oldValue)
            settings.save()
        }
    }
    @Published public var accounts: [AccountProfile] = []
    @Published public var accountStatus: [PanKind: AccountStatus] = [:]
    @Published public var history: [HistoryEntry] = []
    @Published public var favorites: [FavoriteItem] = []
    @Published public var pendingRecords: [PendingTaskRecord] = []
    @Published public var completedRecords: [CompletedRecord] = []
    @Published public var advisorSamples: [AdvisorSample] = []
    @Published public var logs: [LogEntry] = []

    // Share link parser & file browser state
    @Published public var shareUrlInput: String = ""
    @Published public var sharePasscodeInput: String = ""
    @Published public var activeShareRef: PanShareRef? = nil
    @Published public var currentEntries: [PanFileEntry] = []
    @Published public var selectedEntryIds: Set<String> = []
    @Published public var breadcrumbs: [BreadcrumbItem] = []
    @Published public var isLoadingEntries: Bool = false
    @Published public var browserError: String = ""

    // Active tasks & smoothed bottom status bar metrics
    @Published public var tasks: [DownloadTaskItem] = []
    @Published public var totalSmoothedSpeedBps: Double = 0
    @Published public var speedHistorySamples: [Double] = []
    @Published public var effectiveDiskMedia: DiskMediaKind = .ssd

    // Export modal payload
    @Published public var exportModalItems: [LinkExporter.Item] = []
    @Published public var exportModalPan: PanKind = .quark
    @Published public var showExportSheet: Bool = false

    // Platform & engine services
    public let scheduler: DownloadScheduler
    private let sleepGuard = SleepGuard()
    public let trayManager = TrayManager()
    public let miniWindow = MiniWindowController()
    public let notifyToast = NotifyToastController()
    public let cleanupJournal = StoredCleanupJournal()
    private let updateDownloader = QuarkUpdateDownloader()
    private let linkRefreshSerializer = LinkRefreshSerializer()

    // Timers & coordination state
    private var clipboardTimer: Timer?
    private var metricsTimer: Timer?
    private var autoRetryTimer: Timer?
    private var lastClipboardChangeCount: Int = NSPasteboard.general.changeCount
    private var islandDismissTask: Task<Void, Never>?
    private var isIslandHovered: Bool = false
    private var updateInlineClearTask: Task<Void, Never>?
    private var cachedProviders: [PanKind: PanProvider] = [:]
    private var dirCache: [String: [PanFileEntry]] = [:]
    private var quotaCache: [PanKind: (space: PanSpaceInfo, at: Date)] = [:]

    // Per-pan navigation memory & anti-flashback generation tokens
    private var panNavMemory: [PanKind: DriveNavState] = [:]
    private var shareNavSnapshot: ShareNavSnapshot? = nil
    private var dirLoadGeneration: Int = 0
    private var panSwitchGeneration: Int = 0
    private var isSwitchingPan: Bool = false

    // Task grouping, pending sync & auto-retry bookkeeping
    private var taskGroupSeq: Int = 0
    private var suppressPendingSync: Bool = false
    private var deletedPendingDests: [String: Date] = [:]
    private var autoRetryRoundsByDest: [String: Int] = [:]
    private var accountsLoadedCleanly: Bool = false

    // Renewal coordination
    private var renewingPans: Set<PanKind> = []
    private var lastRenewAttemptAt: [PanKind: Date] = [:]
    private var startupValidationDone: Bool = false

    public struct RenewalWebRequest: Identifiable {
        public let id = UUID()
        public let pan: PanKind
        public let profileUUID: UUID?
        public let expectedUserId: String
    }

    public init() {
        let loaded = AppSettings.load()
        self.settings = loaded
        self.browsePan = PanKind.from(raw: loaded.lastBrowsePanRaw)
        self.scheduler = DownloadScheduler(maxConcurrentTasks: loaded.concurrentTasks)

        // Apply engine & network globals immediately
        NetworkProxyOptions.useSystemProxy = loaded.useSystemProxy
        DiskMedia.forcedOverride = loaded.diskMediaOverride.forcedDiskKind
        GlobalRateLimiter.shared.setRate(Int64(max(0, loaded.maxTotalSpeedKBps)) * 1024)
        DownloadSizing.configuredMemoryBudgetBytes = Int64(max(0, loaded.memoryBufferMB)) * 1024 * 1024
        PanProtocolPolicy.applyAll(loaded.allProtocolModes)
        self.effectiveDiskMedia = DiskMedia.detect(forPath: loaded.downloadDir)

        let accRes = AccountStore.loadWithStatus()
        self.accounts = accRes.profiles
        self.accountsLoadedCleanly = accRes.loadedCleanly
        self.history = HistoryStore.load()
        self.favorites = FavoriteStore.load()
        self.pendingRecords = PendingStore.load()
        self.completedRecords = CompletedStore.load()
        self.advisorSamples = AdvisorStore.load()

        for kind in PanKind.allCases {
            accountStatus[kind] = AccountStatus()
        }

        // Surface cached unseen update immediately before throttled network check
        if let cachedVer = UpdateVersion.parse(loaded.cachedLatestTag),
           cachedVer > GitHubReleaseChecker.currentVersion,
           loaded.ignoredVersionTag != loaded.cachedLatestTag {
            self.hasUnseenUpdate = true
        }

        installProviderGlobalHooks()

        appendLog("GeZi for macOS v\(GitHubReleaseChecker.currentVersion) 已启动（磁盘介质：\(effectiveDiskMedia.rawValue)）")

        startClipboardMonitor()
        startMetricsAndAutoRetryTimers()

        Task {
            await validateAllConfiguredAccounts()
            self.startupValidationDone = true
            await self.sweepStaleTransfersIfSafe()
            if !self.pendingRecords.isEmpty {
                self.showPendingSheet = true
            }
            await self.checkForUpdates(manual: false)
        }
    }

    private func applyRuntimeSettings(oldValue: AppSettings) {
        NetworkProxyOptions.useSystemProxy = settings.useSystemProxy
        DiskMedia.forcedOverride = settings.diskMediaOverride.forcedDiskKind
        GlobalRateLimiter.shared.setRate(Int64(max(0, settings.maxTotalSpeedKBps)) * 1024)
        DownloadSizing.configuredMemoryBudgetBytes = Int64(max(0, settings.memoryBufferMB)) * 1024 * 1024
        PanProtocolPolicy.applyAll(settings.allProtocolModes)

        let newMedia = DiskMedia.detect(forPath: settings.downloadDir)
        if effectiveDiskMedia != newMedia {
            effectiveDiskMedia = newMedia
        }

        let effectiveConcurrent = (newMedia == .hdd) ? 1 : settings.concurrentTasks
        Task {
            await scheduler.updateMaxConcurrentTasks(effectiveConcurrent)
            if oldValue.memoryBufferMB != settings.memoryBufferMB {
                await scheduler.updateMemoryBufferLimits()
            }
        }

        if oldValue.themeMode != settings.themeMode {
            syncFloatingAppearances()
        }
    }

    public func syncFloatingAppearances() {
        miniWindow.syncAppearance(themeMode: settings.themeMode)
        notifyToast.syncAppearance(themeMode: settings.themeMode)
    }

    private func installProviderGlobalHooks() {
        AdaptiveChunkTransport.log = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg, isDetail: true)
            }
        }

        // Quark / UC cookie rotation writeback (always targets the owning pan!)
        QuarkClient.cookieRotatedSink = { [weak self] kind, oldCookie, newCookie in
            Task { @MainActor in
                guard let self, !newCookie.isEmpty, newCookie != oldCookie else { return }
                if kind == .quark {
                    if self.settings.quarkCookie.isEmpty || self.settings.quarkCookie == oldCookie {
                        self.settings.quarkCookie = newCookie
                    }
                } else if kind == .uc {
                    if self.settings.ucCookie.isEmpty || self.settings.ucCookie == oldCookie {
                        self.settings.ucCookie = newCookie
                    }
                }
                self.mirrorCredentialToAccountStore(kind: kind, oldCredential: oldCookie, newCredential: newCookie)
                self.appendLog("[\(kind.shortName)] 已静默回写轮换后的会话 Cookie", isDetail: true)
            }
        }

        // Aliyun refresh_token rotation writeback
        AliyunClient.tokenRenewed = { [weak self] oldRt, newRt in
            Task { @MainActor in
                guard let self, !newRt.isEmpty else { return }
                if self.settings.aliyunRefreshToken.isEmpty || self.settings.aliyunRefreshToken == oldRt {
                    self.settings.aliyunRefreshToken = newRt
                    self.settings.aliyunAccessToken = ""
                }
                self.mirrorCredentialToAccountStore(kind: .aliyun, oldCredential: "rt:\(oldRt)", newCredential: "rt:\(newRt)")
                self.appendLog("[阿里] 已静默回写轮换后的 refresh_token", isDetail: true)
            }
        }

        // Aliyun device identity preservation (NEVER overwrite existing deviceId to avoid 10-device cap!)
        AliyunClient.deviceIdentityCreated = { [weak self] devId, privKey in
            Task { @MainActor in
                guard let self, !devId.isEmpty, !privKey.isEmpty else { return }
                if self.settings.aliyunDeviceId.isEmpty {
                    self.settings.aliyunDeviceId = devId
                    self.settings.aliyunDevicePrivateKey = privKey
                }
            }
        }

        // Xunlei token renewal writeback
        XunleiClient.tokenRenewed = { [weak self] oldPan, newAccess, newRefresh, fromWeb in
            Task { @MainActor in
                guard let self, !newAccess.isEmpty else { return }
                if self.settings.xunleiPanToken.isEmpty || self.settings.xunleiPanToken == oldPan {
                    self.settings.xunleiPanToken = newAccess
                    if !newRefresh.isEmpty {
                        if fromWeb {
                            self.settings.xunleiWebRefreshToken = newRefresh
                        } else {
                            self.settings.xunleiRefreshToken = newRefresh
                        }
                    }
                    self.settings.xunleiRefreshFailStreak = 0
                    self.settings.xunleiRenewFailedTicks = 0
                }
                self.mirrorXunleiSecretToAccountStore(oldPan: oldPan, newAccess: newAccess, newRefresh: newRefresh, fromWeb: fromWeb)
                self.appendLog("[迅雷] 已静默回写续期令牌", isDetail: true)
            }
        }

        XunleiClient.captchaInvalidated = {
            Task { @MainActor in
                XunleiWebCaptchaFetcher.shared.invalidate()
            }
        }
    }

    // MARK: - Computed Metrics

    public var waitingLinkCount: Int {
        tasks.filter { $0.state == .waitingLink }.count
    }

    public var activeDownloadCount: Int {
        tasks.filter { $0.state == .downloading || $0.state == .preparing || $0.state == .queued }.count
    }

    public var totalSpeedBps: Double {
        totalSmoothedSpeedBps
    }

    public var overallActiveProgress: Double {
        let active = tasks.filter { $0.state == .downloading || $0.state == .preparing }
        guard !active.isEmpty else { return 0 }
        let sum = active.reduce(0.0) { $0 + $1.progressFraction }
        return sum / Double(active.count)
    }

    public var aggregateActiveBytes: (done: Int64, total: Int64) {
        let active = tasks.filter { [.waitingLink, .queued, .preparing, .downloading, .paused].contains($0.state) }
        let done = active.reduce(Int64(0)) { $0 + $1.downloadedBytes }
        let total = active.reduce(Int64(0)) { $0 + max($1.totalBytes, $1.downloadedBytes) }
        return (done, total)
    }

    public var filteredTasks: [DownloadTaskItem] {
        switch taskFilter {
        case .all: return tasks
        case .active: return tasks.filter { [.waitingLink, .queued, .preparing, .downloading, .paused].contains($0.state) }
        case .failed: return tasks.filter { $0.state == .failed }
        case .completed: return tasks.filter { $0.state == .completed }
        }
    }

    public var visibleLogs: [LogEntry] {
        if settings.logVerbose { return logs }
        return logs.filter { LogClassify.shouldDisplay(line: $0.message, isDetailFlag: $0.isDetail, verboseMode: false) }
    }

    public func advisorVerdict(for kind: PanKind) -> AdvisorVerdict {
        AdvisorEngine.adviseFor(samples: advisorSamples, panKind: kind)
    }

    public var currentDiskMedia: DiskMediaKind {
        effectiveDiskMedia
    }

    // MARK: - Dynamic Island & Logging

    public func showToast(_ text: String, level: ToastMessage.Level = .info) {
        showIslandNotice(text, level: level)
    }

    public func showIslandNotice(_ text: String, level: ToastMessage.Level = .info) {
        toast = ToastMessage(text: text, level: level)
        island = IslandState(mode: .notice(text: text, level: level))
        let secs = min(6.0, max(2.0, 2.0 + Double(max(0, text.count - 10)) / 10.0))
        scheduleIslandDismiss(after: secs)
    }

    public func showIslandQueued(files: Int, totalBytes: Int64) {
        island = IslandState(mode: .queued(files: files, totalBytes: totalBytes))
        scheduleIslandDismiss(after: 4.0)
    }

    public func setIslandStage(_ text: String) {
        islandDismissTask?.cancel()
        island = IslandState(mode: .stage(text: text))
    }

    public func clearIslandStage() {
        if case .stage = island?.mode {
            island = nil
        }
    }

    public func setIslandHovered(_ hovering: Bool) {
        isIslandHovered = hovering
        if hovering {
            islandDismissTask?.cancel()
        } else if let mode = island?.mode {
            switch mode {
            case .notice(let text, _):
                let secs = min(4.0, max(1.8, 1.8 + Double(max(0, text.count - 10)) / 15.0))
                scheduleIslandDismiss(after: secs)
            case .queued:
                scheduleIslandDismiss(after: 2.5)
            case .updateDone:
                scheduleIslandDismiss(after: 10.0)
            case .stage, .updateProgress:
                break
            }
        }
    }

    public func dismissIsland() {
        islandDismissTask?.cancel()
        island = nil
        toast = nil
    }

    private func scheduleIslandDismiss(after seconds: TimeInterval) {
        islandDismissTask?.cancel()
        let capturedId = island?.id
        islandDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1.0, seconds) * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.isIslandHovered else { return }
            if self.island?.id == capturedId {
                self.island = nil
                self.toast = nil
            }
        }
    }

    public func appendLog(_ raw: String, isDetail: Bool? = nil) {
        let safe = LogRedactor.redact(raw)
        let detail = isDetail ?? LogClassify.isDiagnosticOnly(safe)
        if var last = logs.last, last.message == safe, last.isDetail == detail {
            last.repeatCount += 1
            logs[logs.count - 1] = last
        } else {
            logs.append(LogEntry(timestamp: Date(), message: safe, isDetail: detail))
            if logs.count > 1200 {
                logs.removeFirst(logs.count - 1200)
            }
        }
    }

    // MARK: - Provider Factory & Per-Pan Credentials

    public func invalidateProvider(for kind: PanKind) {
        cachedProviders.removeValue(forKey: kind)
        quotaCache.removeValue(forKey: kind)
        let prefix = "\(kind.keyName):"
        dirCache = dirCache.filter { !$0.key.hasPrefix(prefix) }
    }

    private func ensureXunleiAppDeviceId() -> String {
        if !settings.xunleiDeviceId.isEmpty,
           let norm = XunleiProtocol.normalizeDeviceId(settings.xunleiDeviceId), !norm.isEmpty {
            return norm
        }
        let generated = XunleiProtocol.newIdentifier()
        settings.xunleiDeviceId = generated
        return generated
    }

    public func makeProvider(for kind: PanKind) -> PanProvider {
        if let existing = cachedProviders[kind] {
            return existing
        }
        let provider: PanProvider
        switch kind {
        case .quark:
            let q = QuarkClient(cookie: settings.quarkCookie, kind: .quark)
            q.onCookieChanged = { [weak self] newCookie in
                Task { @MainActor in
                    guard let self, !newCookie.isEmpty else { return }
                    self.settings.quarkCookie = newCookie
                    self.appendLog("[夸克] 已自动续期会话 Cookie", isDetail: true)
                }
            }
            provider = q

        case .uc:
            provider = UcDriveClient(cookie: settings.ucCookie)

        case .aliyun:
            let ali = AliyunClient(
                refreshToken: settings.aliyunRefreshToken,
                accessToken: settings.aliyunAccessToken,
                deviceId: settings.aliyunDeviceId,
                devicePrivateKey: settings.aliyunDevicePrivateKey
            )
            ali.onTokenRotated = { [weak self] newRt, devId, privKey in
                Task { @MainActor in
                    guard let self else { return }
                    if !newRt.isEmpty {
                        self.settings.aliyunRefreshToken = newRt
                        self.settings.aliyunAccessToken = ""
                    }
                    if self.settings.aliyunDeviceId.isEmpty && !devId.isEmpty {
                        self.settings.aliyunDeviceId = devId
                    }
                    if self.settings.aliyunDevicePrivateKey.isEmpty && !privKey.isEmpty {
                        self.settings.aliyunDevicePrivateKey = privKey
                    }
                }
            }
            provider = ali

        case .xunlei:
            let isApp = XunleiProtocol.isAppToken(settings.xunleiPanToken)
            let appDev = ensureXunleiAppDeviceId()
            let chosenDev = isApp ? appDev : (settings.xunleiWebDeviceId.isEmpty ? appDev : settings.xunleiWebDeviceId)
            let xl = XunleiClient(
                panToken: settings.xunleiPanToken,
                captchaToken: settings.xunleiCaptchaToken,
                deviceId: chosenDev,
                refreshToken: settings.xunleiRefreshToken,
                webRefreshToken: settings.xunleiWebRefreshToken,
                appDeviceId: appDev
            )
            xl.captchaRefresher = { [weak self] clientId in
                let res = await XunleiWebCaptchaFetcher.shared.fetch(clientId: clientId)
                if let dev = res.deviceId, !dev.isEmpty {
                    await MainActor.run {
                        self?.settings.xunleiWebDeviceId = dev
                        if let cap = res.captcha, !cap.isEmpty {
                            self?.settings.xunleiCaptchaToken = cap
                        }
                    }
                }
                return res
            }
            provider = xl
        }
        cachedProviders[kind] = provider
        return provider
    }

    // MARK: - Startup Concurrent Validation & Renewal

    /// Validates all configured cloud drives concurrently (max 3 in flight, ordered active -> lastBrowse -> rest).
    /// Never opens interactive login popups during startup validation.
    public func validateAllConfiguredAccounts(forceAll: Bool = false) async {
        let configured = PanKind.allCases.filter { settings.hasCredential(for: $0) }
        guard !configured.isEmpty else {
            for k in PanKind.allCases { accountStatus[k] = AccountStatus(isLoggedIn: false) }
            return
        }

        var ordered: [PanKind] = []
        if configured.contains(browsePan) { ordered.append(browsePan) }
        let lastPan = PanKind.from(raw: settings.lastBrowsePanRaw)
        if configured.contains(lastPan) && !ordered.contains(lastPan) { ordered.append(lastPan) }
        for k in configured where !ordered.contains(k) { ordered.append(k) }

        let targets = forceAll ? ordered : ordered.filter { accountStatus[$0]?.isLoggedIn != true }
        let batchSize = 3
        var idx = 0
        while idx < targets.count {
            let batch = Array(targets[idx..<min(idx + batchSize, targets.count)])
            idx += batchSize
            await withTaskGroup(of: Void.self) { group in
                for kind in batch {
                    group.addTask { @MainActor [weak self] in
                        await self?.validateAccount(for: kind, isStartup: !forceAll)
                    }
                }
            }
        }
    }

    public func validateAccount(for kind: PanKind, isStartup: Bool = false) async {
        guard settings.hasCredential(for: kind) else {
            accountStatus[kind] = AccountStatus(isLoggedIn: false)
            return
        }
        var st = accountStatus[kind] ?? AccountStatus()
        st.isValidating = true
        st.errorText = ""
        accountStatus[kind] = st

        let provider = makeProvider(for: kind)
        if let xl = provider as? XunleiClient {
            xl.deferCaptcha = isStartup
        }
        var (ok, nick) = await provider.validate()
        if let xl = provider as? XunleiClient {
            xl.deferCaptcha = false
        }

        // Silent HTTP token refresh on expiry for token-based pans (no interactive popups at startup!)
        if !ok && kind == .aliyun && provider.loginState == .expired {
            if await trySilentRenewAliyun(manual: false) {
                invalidateProvider(for: .aliyun)
                let renewed = makeProvider(for: .aliyun)
                (ok, nick) = await renewed.validate()
            }
        } else if !ok && kind == .xunlei && provider.loginState == .expired {
            if await trySilentRenewXunlei(manual: false) {
                invalidateProvider(for: .xunlei)
                let renewed = makeProvider(for: .xunlei)
                if let xl = renewed as? XunleiClient { xl.deferCaptcha = true }
                (ok, nick) = await renewed.validate()
                if let xl = renewed as? XunleiClient { xl.deferCaptcha = false }
            }
        }

        let finalProvider = makeProvider(for: kind)
        let space: PanSpaceInfo = ok ? await fetchQuotaCached(for: kind, provider: finalProvider) : PanSpaceInfo()

        if ok {
            if let ali = finalProvider as? AliyunClient, !ali.userId.isEmpty {
                settings.aliyunUserId = ali.userId
            }
            if kind == .xunlei {
                settings.xunleiRefreshFailStreak = 0
                settings.xunleiRenewFailedTicks = 0
            }
            if kind == .aliyun {
                settings.aliyunRenewFailedTicks = 0
            }
        }

        let errMsg = finalProvider.lastError
        let loginState = ok ? .valid : finalProvider.loginState
        let needsRenew = !ok && kind.isTokenBased && (loginState == .expired || errMsg.contains("过期") || errMsg.contains("refresh_token"))

        // Surface Aliyun device limit clearly in Dynamic Island + NotifyToast
        if !ok && kind == .aliyun && AliyunClient.isDeviceLimitError(code: "", message: errMsg) {
            showIslandNotice(AliyunClient.deviceLimitUserMessage, level: .warning)
            notifyToast.show(title: "阿里云盘设备数已达上限", message: AliyunClient.deviceLimitUserMessage, kind: .warning, themeMode: settings.themeMode)
        }

        let rawNick = ok ? (nick.isEmpty ? finalProvider.accountName : nick) : ""
        let safeNick = AccountIdentity.isNickFromOtherPan(kind: kind, nick: rawNick) ? "\(kind.displayName)用户" : rawNick
        let rawAvatar = ok ? finalProvider.avatarUrl : ""
        let safeAvatar = AccountIdentity.isAvatarFromOtherPan(kind: kind, url: rawAvatar) ? "" : rawAvatar

        accountStatus[kind] = AccountStatus(
            isLoggedIn: ok,
            isValidating: false,
            needsRenewal: needsRenew,
            loginState: loginState,
            accountId: ok ? finalProvider.accountId : "",
            nickname: safeNick,
            avatarUrl: safeAvatar,
            space: space,
            errorText: ok ? "" : (errMsg.isEmpty ? (needsRenew ? "授权已过期，点击「续期」恢复" : "登录态暂不可用或已过期") : errMsg)
        )

        if ok {
            saveOrUpdateAccountProfile(
                kind: kind,
                accountId: finalProvider.accountId,
                nickname: safeNick,
                avatarUrl: safeAvatar
            )
            appendLog("[账号] \(kind.displayName) 登录有效：\(safeNick)")
        } else {
            appendLog("[账号] \(kind.displayName) 校验未通过：\(accountStatus[kind]?.errorText ?? "")")
        }
    }

    private func fetchQuotaCached(for kind: PanKind, provider: PanProvider) async -> PanSpaceInfo {
        if let cached = quotaCache[kind], Date().timeIntervalSince(cached.at) < Self.quotaCacheSeconds {
            return cached.space
        }
        // 15-second overall cap so a slow quota endpoint never stalls validation or pan switching
        let fetched: PanSpaceInfo = await withTaskGroup(of: PanSpaceInfo?.self) { group in
            group.addTask { await provider.getSpace() }
            group.addTask {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? PanSpaceInfo()
        }
        if fetched.total > 0 {
            quotaCache[kind] = (fetched, Date())
        }
        return fetched
    }

    /// Manual renewal triggered by clicking `续期` in LoginView (only for token-based pans: Aliyun / Xunlei).
    public func renewAccount(for kind: PanKind) async {
        guard kind.isTokenBased else { return }
        guard !renewingPans.contains(kind) else { return }

        if kind == .aliyun {
            settings.aliyunRenewFailedTicks = 0
            lastRenewAttemptAt.removeValue(forKey: .aliyun)
            if await trySilentRenewAliyun(manual: true) {
                invalidateProvider(for: .aliyun)
                await validateAccount(for: .aliyun)
                return
            }
            // Silent refresh failed: open visible per-account WebView with clearSessionOnStart = false
            guard !LoginWindowMutex.shared.isManualLoginOpen else {
                showIslandNotice("请先关闭当前登录窗口后再续期", level: .warning)
                return
            }
            let uuid = aliyunProfileUUID(for: settings.aliyunUserId)
            renewalWebLoginRequest = RenewalWebRequest(pan: .aliyun, profileUUID: uuid, expectedUserId: settings.aliyunUserId)
        } else if kind == .xunlei {
            settings.xunleiRenewFailedTicks = 0
            settings.xunleiRefreshFailStreak = 0
            lastRenewAttemptAt.removeValue(forKey: .xunlei)
            XunleiWebCaptchaFetcher.shared.resetCooldown()
            if await trySilentRenewXunlei(manual: true) {
                invalidateProvider(for: .xunlei)
                await validateAccount(for: .xunlei)
                return
            }
            let msg = "迅雷自动续期失败，请点击「内嵌登录」或「短信/密码」重新登录"
            showIslandNotice(msg, level: .warning)
            notifyToast.show(title: "迅雷云盘续期失败", message: msg, kind: .warning, themeMode: settings.themeMode)
        }
    }

    private func trySilentRenewAliyun(manual: Bool) async -> Bool {
        guard !renewingPans.contains(.aliyun) else { return false }
        if !manual {
            if let last = lastRenewAttemptAt[.aliyun], Date().timeIntervalSince(last) < Self.renewMemoryDebounceSeconds {
                return false
            }
            let failedAt = TimeInterval(settings.aliyunRenewFailedTicks)
            if failedAt > 0 && Date().timeIntervalSince1970 - failedAt < Self.renewPersistentCooldownSeconds {
                return false
            }
        }
        renewingPans.insert(.aliyun)
        lastRenewAttemptAt[.aliyun] = Date()
        defer { renewingPans.remove(.aliyun) }

        guard !settings.aliyunRefreshToken.isEmpty else { return false }
        let probe = AliyunClient(
            refreshToken: settings.aliyunRefreshToken,
            accessToken: settings.aliyunAccessToken,
            deviceId: settings.aliyunDeviceId,
            devicePrivateKey: settings.aliyunDevicePrivateKey
        )
        let ok = await probe.trySilentRefresh()
        if ok {
            if !probe.refreshToken.isEmpty {
                settings.aliyunRefreshToken = probe.refreshToken
                settings.aliyunAccessToken = ""
            }
            settings.aliyunRenewFailedTicks = 0
            appendLog("[阿里] 静默续期成功", isDetail: true)
            return true
        }
        settings.aliyunRenewFailedTicks = Int64(Date().timeIntervalSince1970)
        if !manual {
            let msg = "阿里云盘授权已过期，请前往「登录」页点击续期"
            showIslandNotice(msg, level: .warning)
            notifyToast.show(title: "阿里云盘需要续期", message: msg, kind: .warning, themeMode: settings.themeMode)
        }
        return false
    }

    private func trySilentRenewXunlei(manual: Bool) async -> Bool {
        guard !renewingPans.contains(.xunlei) else { return false }
        if !manual {
            if settings.xunleiRefreshFailStreak >= 2 {
                return false // 2x-400 stop-loss (v2.4.5)
            }
            if let last = lastRenewAttemptAt[.xunlei], Date().timeIntervalSince(last) < Self.renewMemoryDebounceSeconds {
                return false
            }
            let failedAt = TimeInterval(settings.xunleiRenewFailedTicks)
            if failedAt > 0 && Date().timeIntervalSince1970 - failedAt < Self.renewPersistentCooldownSeconds {
                return false
            }
        }
        renewingPans.insert(.xunlei)
        lastRenewAttemptAt[.xunlei] = Date()
        defer { renewingPans.remove(.xunlei) }

        // Backfill missing refresh tokens from account store `xlrec:` if needed
        if settings.xunleiWebRefreshToken.isEmpty && settings.xunleiRefreshToken.isEmpty,
           let primary = accounts.first(where: { $0.panKind == .xunlei && $0.isPrimary }) ?? accounts.first(where: { $0.panKind == .xunlei }),
           let rec = XunleiProtocol.tryParseRecord(primary.credential) {
            if !rec.refreshToken.isEmpty { settings.xunleiWebRefreshToken = rec.refreshToken }
            if !rec.appRefreshToken.isEmpty { settings.xunleiRefreshToken = rec.appRefreshToken }
        }

        let oldPan = settings.xunleiPanToken
        let req = XunleiRefreshRequest(
            panToken: oldPan,
            appRefreshToken: settings.xunleiRefreshToken,
            webRefreshToken: settings.xunleiWebRefreshToken,
            appDeviceId: ensureXunleiAppDeviceId(),
            webDeviceId: settings.xunleiWebDeviceId
        )
        let outcome = await XunleiTokenRenewer.shared.renew(req)
        if outcome.ok {
            settings.xunleiPanToken = outcome.accessToken
            if !outcome.refreshToken.isEmpty {
                if outcome.fromWeb {
                    settings.xunleiWebRefreshToken = outcome.refreshToken
                } else {
                    settings.xunleiRefreshToken = outcome.refreshToken
                }
            }
            settings.xunleiRefreshFailStreak = 0
            settings.xunleiRenewFailedTicks = 0
            mirrorXunleiSecretToAccountStore(oldPan: oldPan, newAccess: outcome.accessToken, newRefresh: outcome.refreshToken, fromWeb: outcome.fromWeb)
            appendLog("[迅雷] 静默续期成功", isDetail: true)
            return true
        }

        settings.xunleiRenewFailedTicks = Int64(Date().timeIntervalSince1970)
        if outcome.isHardRejected {
            settings.xunleiRefreshFailStreak += 1
        }
        if settings.xunleiRefreshFailStreak >= 2 {
            let msg = "迅雷云盘续期凭证已彻底失效（连续被拒绝 2 次），已停止自动续期，请重新登录"
            showIslandNotice(msg, level: .warning)
            notifyToast.show(title: "迅雷云盘需重新登录", message: msg, kind: .warning, themeMode: settings.themeMode)
        } else if !manual {
            let msg = "迅雷云盘授权续期失败，请前往「登录」页点击续期"
            showIslandNotice(msg, level: .warning)
            notifyToast.show(title: "迅雷云盘续期失败", message: msg, kind: .warning, themeMode: settings.themeMode)
        }
        return false
    }

    public func aliyunProfileUUID(for userId: String) -> UUID? {
        guard !userId.isEmpty, let str = settings.aliyunAccountProfiles[userId] else { return nil }
        return UUID(uuidString: str)
    }

    public func bindAliyunProfileUUID(_ uuid: UUID, for userId: String) {
        guard !userId.isEmpty else { return }
        settings.aliyunAccountProfiles[userId] = uuid.uuidString
    }

    /// Applies a newly captured credential (from QR login, WKWebView login, or manual paste).
    public func applyCredential(_ raw: String, for kind: PanKind, aliyunProfileUUID: UUID? = nil) async {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        switch kind {
        case .quark:
            settings.quarkCookie = CookieText.normalize(cleaned)
        case .uc:
            settings.ucCookie = CookieText.normalize(cleaned)
        case .aliyun:
            if cleaned.hasPrefix("at:") {
                settings.aliyunAccessToken = String(cleaned.dropFirst(3))
                settings.aliyunRefreshToken = ""
            } else if cleaned.hasPrefix("rt:") {
                settings.aliyunRefreshToken = String(cleaned.dropFirst(3))
                settings.aliyunAccessToken = ""
            } else {
                settings.aliyunRefreshToken = cleaned
                settings.aliyunAccessToken = ""
            }
            settings.aliyunRenewFailedTicks = 0
        case .xunlei:
            if let rec = XunleiProtocol.tryParseRecord(cleaned) {
                settings.xunleiPanToken = rec.accessToken
                if !rec.refreshToken.isEmpty { settings.xunleiWebRefreshToken = rec.refreshToken }
                if !rec.appRefreshToken.isEmpty { settings.xunleiRefreshToken = rec.appRefreshToken }
                if !rec.sub.isEmpty { settings.xunleiWebSub = rec.sub }
                if !rec.deviceId.isEmpty { settings.xunleiWebDeviceId = rec.deviceId }
                if !rec.captchaToken.isEmpty { settings.xunleiCaptchaToken = rec.captchaToken }
            } else {
                settings.xunleiPanToken = cleaned
            }
            settings.xunleiRenewFailedTicks = 0
            settings.xunleiRefreshFailStreak = 0
        }

        invalidateProvider(for: kind)
        await validateAccount(for: kind)

        if kind == .aliyun, let uuid = aliyunProfileUUID, !settings.aliyunUserId.isEmpty {
            bindAliyunProfileUUID(uuid, for: settings.aliyunUserId)
        }

        if accountStatus[kind]?.isLoggedIn == true {
            showIslandNotice("\(kind.displayName)登录成功：\(accountStatus[kind]?.nickname ?? "")", level: .success)
        } else {
            showIslandNotice("\(kind.displayName)凭证已保存，但校验未通过", level: .warning)
        }
    }

    public func logout(kind: PanKind, clearNavIfActive: Bool = true) {
        switch kind {
        case .quark:
            settings.quarkCookie = ""
        case .uc:
            settings.ucCookie = ""
        case .aliyun:
            settings.aliyunRefreshToken = ""
            settings.aliyunAccessToken = ""
            settings.aliyunUserId = ""
            // Preserve aliyunDeviceId / aliyunDevicePrivateKey to avoid burning Aliyun's 10-device cap
        case .xunlei:
            settings.xunleiPanToken = ""
            settings.xunleiRefreshToken = ""
            settings.xunleiWebRefreshToken = ""
            settings.xunleiWebSub = ""
            settings.xunleiWebDeviceId = ""
            settings.xunleiCaptchaToken = ""
            settings.xunleiRefreshFailStreak = 0
        }
        invalidateProvider(for: kind)
        panNavMemory.removeValue(forKey: kind)
        accountStatus[kind] = AccountStatus(isLoggedIn: false)
        if clearNavIfActive && browseMode == .myDrive && browsePan == kind {
            currentEntries = []
            breadcrumbs = []
        }
        showIslandNotice("已退出\(kind.displayName)账号", level: .info)
        appendLog("[账号] 已退出 \(kind.displayName)")
    }

    /// Manually cleans the `/GeZi` transit folder for a given cloud drive.
    public func cleanupTransferFolder(for kind: PanKind) async {
        guard settings.hasCredential(for: kind) else {
            showIslandNotice("请先登录\(kind.displayName)", level: .warning)
            return
        }
        setIslandStage("正在清理\(kind.shortName)中转目录…")
        defer { clearIslandStage() }
        do {
            let count = try await makeProvider(for: kind).cleanupTransferFolder()
            if count > 0 {
                showIslandNotice("已清理\(kind.shortName)中转目录中的 \(count) 个临时项目", level: .success)
                appendLog("[清理] \(kind.displayName) 中转目录清理完成（\(count) 项）")
            } else {
                showIslandNotice("\(kind.shortName)中转目录已经很干净", level: .info)
            }
        } catch {
            showIslandNotice("清理\(kind.shortName)中转失败：\(error.localizedDescription)", level: .error)
        }
    }

    private func sweepStaleTransfersIfSafe() async {
        guard settings.autoCleanTransfer else { return }
        // Hard rule: skip startup sweep if any pending/unfinished or live tasks exist (they may rely on SavedFid)
        guard pendingRecords.isEmpty, activeDownloadCount == 0, waitingLinkCount == 0 else { return }
        let loggedInPans = PanKind.allCases.filter { accountStatus[$0]?.isLoggedIn == true }
        guard !loggedInPans.isEmpty else { return }

        // 1. Sweep crash-recovery journal entries
        let entries = cleanupJournal.snapshot()
        let grouped = Dictionary(grouping: entries, by: \.panKind)
        for (kind, list) in grouped where loggedInPans.contains(kind) {
            let ids = list.map(\.storedId)
            await makeProvider(for: kind).cleanupStored(ids: ids)
            cleanupJournal.forgetStored(panKind: kind, ids: ids)
            appendLog("[清理] 已清理启动残留的 \(kind.displayName) 临时转存（\(ids.count) 项）", isDetail: true)
        }

        // 2. Purge legacy `GeZi临时转存_*` root folders & Xunlei stale `/GeZi` duplicates
        for kind in loggedInPans {
            let provider = makeProvider(for: kind)
            if let cleaner = provider as? PanLegacyTempCleaner {
                let removed = await cleaner.purgeLegacyTempFolders()
                if removed > 0 {
                    appendLog("[清理] 已清理 \(kind.displayName) 旧版临时目录 \(removed) 个", isDetail: true)
                }
            }
            if let xl = provider as? XunleiClient {
                _ = await xl.purgeTempFolder()
            }
        }
    }

    // MARK: - Account Store (Real AccountIdentity Dedupe + Per-Pan Isolation)

    private func buildStoredCredential(for kind: PanKind) -> (cred: String, extra: String, dev: String, priv: String) {
        switch kind {
        case .quark:
            return (settings.quarkCookie, "", "", "")
        case .uc:
            return (settings.ucCookie, "", "", "")
        case .aliyun:
            let cred = settings.aliyunRefreshToken.isEmpty ? ("at:" + settings.aliyunAccessToken) : ("rt:" + settings.aliyunRefreshToken)
            return (cred, "", settings.aliyunDeviceId, settings.aliyunDevicePrivateKey)
        case .xunlei:
            let rec = XunleiProtocol.buildRecord(
                accessToken: settings.xunleiPanToken,
                refreshToken: settings.xunleiWebRefreshToken,
                sub: settings.xunleiWebSub,
                deviceId: settings.xunleiWebDeviceId,
                captchaToken: settings.xunleiCaptchaToken,
                appRefreshToken: settings.xunleiRefreshToken
            )
            let extra = settings.xunleiWebRefreshToken.isEmpty ? settings.xunleiRefreshToken : settings.xunleiWebRefreshToken
            return (rec, extra, settings.xunleiWebDeviceId, "")
        }
    }

    private func saveOrUpdateAccountProfile(kind: PanKind, accountId: String, nickname: String, avatarUrl: String) {
        let built = buildStoredCredential(for: kind)
        guard !built.cred.isEmpty else { return }

        let safeNick = AccountIdentity.isNickFromOtherPan(kind: kind, nick: nickname) ? "\(kind.displayName)用户" : (nickname.isEmpty ? "\(kind.displayName)用户" : nickname)
        let safeAvatar = AccountIdentity.isAvatarFromOtherPan(kind: kind, url: avatarUrl) ? "" : avatarUrl
        let newFp = AccountIdentity.fingerprint(credential: built.cred, accountId: accountId.isEmpty ? nil : accountId)

        // Clear primary flag only within `kind`
        for i in accounts.indices where accounts[i].panKind == kind {
            accounts[i].isPrimary = false
        }

        if let idx = accounts.firstIndex(where: { prof in
            guard prof.panKind == kind else { return false }
            if !accountId.isEmpty && prof.accountId == accountId { return true }
            if AccountIdentity.isSameAccount(prof.identityFingerprint, newFp) { return true }
            return false
        }) {
            accounts[idx].accountId = accountId.isEmpty ? accounts[idx].accountId : accountId
            accounts[idx].nickname = safeNick
            if !safeAvatar.isEmpty { accounts[idx].avatarUrl = safeAvatar }
            accounts[idx].credential = built.cred
            accounts[idx].extraToken = built.extra
            accounts[idx].deviceId = built.dev
            accounts[idx].devicePrivateKey = built.priv
            accounts[idx].isPrimary = true
            accounts[idx].healthState = .active
            accounts[idx].savedAt = Date()
        } else {
            accounts.insert(AccountProfile(
                panKind: kind,
                accountId: accountId,
                nickname: safeNick,
                avatarUrl: safeAvatar,
                credential: built.cred,
                extraToken: built.extra,
                deviceId: built.dev,
                devicePrivateKey: built.priv,
                isPrimary: true,
                healthState: .active
            ), at: 0)
        }
        accounts = AccountStore.dedupeAll(accounts)
        AccountStore.save(accounts)
    }

    private func mirrorCredentialToAccountStore(kind: PanKind, oldCredential: String, newCredential: String) {
        if let idx = accounts.firstIndex(where: { $0.panKind == kind && $0.credential == oldCredential })
            ?? accounts.firstIndex(where: { $0.panKind == kind && $0.isPrimary }) {
            accounts[idx].credential = newCredential
            accounts[idx].savedAt = Date()
            AccountStore.save(accounts)
        }
    }

    private func mirrorXunleiSecretToAccountStore(oldPan: String, newAccess: String, newRefresh: String, fromWeb: Bool) {
        let idx = accounts.firstIndex(where: { prof in
            guard prof.panKind == .xunlei else { return false }
            if let rec = XunleiProtocol.tryParseRecord(prof.credential) {
                return rec.accessToken == oldPan
            }
            return prof.credential == oldPan
        }) ?? accounts.firstIndex(where: { $0.panKind == .xunlei && $0.isPrimary })

        guard let idx else { return }
        let existing = XunleiProtocol.tryParseRecord(accounts[idx].credential)
        let webRt = fromWeb ? (newRefresh.isEmpty ? (existing?.refreshToken ?? settings.xunleiWebRefreshToken) : newRefresh) : (existing?.refreshToken ?? settings.xunleiWebRefreshToken)
        let appRt = !fromWeb ? (newRefresh.isEmpty ? (existing?.appRefreshToken ?? settings.xunleiRefreshToken) : newRefresh) : (existing?.appRefreshToken ?? settings.xunleiRefreshToken)
        let rebuilt = XunleiProtocol.buildRecord(
            accessToken: newAccess,
            refreshToken: webRt,
            sub: existing?.sub ?? settings.xunleiWebSub,
            deviceId: existing?.deviceId ?? settings.xunleiWebDeviceId,
            captchaToken: existing?.captchaToken ?? settings.xunleiCaptchaToken,
            appRefreshToken: appRt
        )
        accounts[idx].credential = rebuilt
        accounts[idx].extraToken = webRt.isEmpty ? appRt : webRt
        accounts[idx].savedAt = Date()
        AccountStore.save(accounts)
    }

    public func switchAccount(_ profile: AccountProfile) async {
        // Mark primary ONLY inside `profile.panKind`
        for i in accounts.indices where accounts[i].panKind == profile.panKind {
            accounts[i].isPrimary = (accounts[i].id == profile.id)
        }
        AccountStore.save(accounts)

        // Write credential back to settings for that pan ONLY
        switch profile.panKind {
        case .quark:
            settings.quarkCookie = profile.credential
        case .uc:
            settings.ucCookie = profile.credential
        case .aliyun:
            if !profile.deviceId.isEmpty { settings.aliyunDeviceId = profile.deviceId }
            if !profile.devicePrivateKey.isEmpty { settings.aliyunDevicePrivateKey = profile.devicePrivateKey }
            if !profile.accountId.isEmpty { settings.aliyunUserId = profile.accountId }
            await applyCredential(profile.credential, for: .aliyun)
            return
        case .xunlei:
            if let rec = XunleiProtocol.tryParseRecord(profile.credential) {
                settings.xunleiPanToken = rec.accessToken
                settings.xunleiWebRefreshToken = rec.refreshToken
                settings.xunleiRefreshToken = rec.appRefreshToken
                settings.xunleiWebSub = rec.sub
                settings.xunleiWebDeviceId = rec.deviceId
                settings.xunleiCaptchaToken = rec.captchaToken
            } else {
                settings.xunleiPanToken = profile.credential
                settings.xunleiWebRefreshToken = profile.extraToken
                settings.xunleiWebDeviceId = profile.deviceId
            }
        }
        invalidateProvider(for: profile.panKind)
        panNavMemory.removeValue(forKey: profile.panKind)
        await validateAccount(for: profile.panKind)
        showIslandNotice("已切换至 \(profile.nickname)", level: .success)
    }

    /// Per-pan isolated account deletion (upstream v2.5.0 fix: deleting pan B NEVER touches pan A!).
    public func deleteAccountProfile(_ profile: AccountProfile) {
        let targetPan = profile.panKind
        let wasPrimary = profile.isPrimary
        accounts.removeAll { $0.id == profile.id }

        let remainingSamePan = accounts.filter { $0.panKind == targetPan }
        if remainingSamePan.isEmpty {
            // Deleted the last account of `targetPan`: clear ONLY `targetPan` credentials & cache
            logout(kind: targetPan, clearNavIfActive: targetPan == browsePan)
            if browseMode == .myDrive && browsePan == targetPan {
                Task { _ = await trySwitchToAnotherSignedInPan(excluding: targetPan) }
            }
        } else if wasPrimary {
            // Promote next account of `targetPan` only
            if let nextIdx = accounts.firstIndex(where: { $0.panKind == targetPan }) {
                accounts[nextIdx].isPrimary = true
                let nextProf = accounts[nextIdx]
                Task { await switchAccount(nextProf) }
            }
        }
        accounts = AccountStore.dedupeAll(accounts)
        AccountStore.save(accounts)
        showIslandNotice("已删除\(targetPan.shortName)账号：\(profile.nickname)", level: .info)
    }

    // MARK: - Share Parsing, My Drive Browsing & Anti-Flashback Navigation

    public func switchBrowseMode(_ newMode: BrowseMode) {
        guard browseMode != newMode else { return }
        if browseMode == .shareLink {
            shareNavSnapshot = ShareNavSnapshot(
                shareRef: activeShareRef,
                entries: currentEntries,
                breadcrumbs: breadcrumbs,
                selectedIds: selectedEntryIds,
                errorText: browserError
            )
        } else {
            rememberCurrentDriveNav()
        }

        browseMode = newMode
        if newMode == .shareLink {
            if let snap = shareNavSnapshot {
                activeShareRef = snap.shareRef
                currentEntries = snap.entries
                breadcrumbs = snap.breadcrumbs
                selectedEntryIds = snap.selectedIds
                browserError = snap.errorText
                isLoadingEntries = false
            }
        } else {
            Task { await switchMyDrivePan(browsePan, resetIfSame: false) }
        }
    }

    private func rememberCurrentDriveNav() {
        guard browseMode == .myDrive, !breadcrumbs.isEmpty else { return }
        let curFid = breadcrumbs.last?.id ?? "0"
        panNavMemory[browsePan] = DriveNavState(
            currentFid: curFid,
            breadcrumbs: breadcrumbs,
            accountFingerprint: settings.accountFingerprint(for: browsePan)
        )
    }

    /// Switches active MyDrive pan with remembered folder, anti-flashback generation tokens,
    /// and non-blocking 8s gate (never holds lock across network `listOwnDir`/`getSpace`).
    public func switchMyDrivePan(_ pan: PanKind, resetIfSame: Bool = true) async {
        let samePan = (browseMode == .myDrive && browsePan == pan)
        if browseMode == .myDrive {
            rememberCurrentDriveNav()
        }

        browseMode = .myDrive
        panSwitchGeneration += 1
        let mySwitchGen = panSwitchGeneration
        dirLoadGeneration += 1
        let myLoadGen = dirLoadGeneration

        // Immediate clean transition (eliminates old-pan file flash-back!)
        currentEntries = []
        selectedEntryIds = []
        browserError = ""
        isLoadingEntries = true

        // Resolve target folder & breadcrumbs
        let fp = settings.accountFingerprint(for: pan)
        let targetFid: String
        let targetCrumbs: [BreadcrumbItem]
        if resetIfSame && samePan {
            targetFid = "0"
            targetCrumbs = [BreadcrumbItem(id: "0", name: "\(pan.displayName)根目录")]
            panNavMemory.removeValue(forKey: pan)
        } else if let saved = panNavMemory[pan], saved.accountFingerprint == fp, !saved.breadcrumbs.isEmpty {
            targetFid = saved.currentFid
            targetCrumbs = saved.breadcrumbs
        } else {
            targetFid = "0"
            targetCrumbs = [BreadcrumbItem(id: "0", name: "\(pan.displayName)根目录")]
        }

        browsePan = pan
        settings.lastBrowsePanRaw = pan.rawValue
        breadcrumbs = targetCrumbs

        guard settings.hasCredential(for: pan) else {
            isLoadingEntries = false
            // Try switching to another signed-in pan automatically if user just switched into MyDrive
            if !resetIfSame, await trySwitchToAnotherSignedInPan(excluding: pan) {
                return
            }
            browserError = "尚未登录\(pan.displayName)，请先前往「登录」页完成登录"
            showIslandNotice("请先登录\(pan.displayName)", level: .warning)
            return
        }

        await loadMyDrive(pan: pan, parentId: targetFid, preserveBreadcrumbs: true, expectedGen: myLoadGen)
        guard mySwitchGen == panSwitchGeneration else { return }
    }

    @discardableResult
    public func trySwitchToAnotherSignedInPan(excluding failedPan: PanKind) async -> Bool {
        let candidates = PanKind.allCases.filter { $0 != failedPan }
        let ordered = candidates.sorted { a, b in
            let sa = accountStatus[a]
            let sb = accountStatus[b]
            let scoreA = (sa?.isLoggedIn == true ? 2 : 0) + (settings.hasCredential(for: a) && sa?.needsRenewal != true ? 1 : 0)
            let scoreB = (sb?.isLoggedIn == true ? 2 : 0) + (settings.hasCredential(for: b) && sb?.needsRenewal != true ? 1 : 0)
            return scoreA > scoreB
        }
        guard let pick = ordered.first(where: { settings.hasCredential(for: $0) && accountStatus[$0]?.needsRenewal != true }) else {
            return false
        }
        showIslandNotice("\(failedPan.shortName)暂不可用，已自动切换到\(pick.displayName)", level: .info)
        await switchMyDrivePan(pick, resetIfSame: false)
        return true
    }

    public func parseShareInput() async {
        let raw = shareUrlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            showIslandNotice("请先粘贴网盘分享链接或口令", level: .warning)
            return
        }

        if PanUrlParser.isUnsupportedBaiduLink(raw) {
            browserError = "暂不支持百度网盘链接，目前支持夸克、UC、阿里云盘、迅雷云盘。"
            showIslandNotice("暂不支持百度网盘，目前支持夸克/UC/阿里/迅雷", level: .warning)
            return
        }

        dirLoadGeneration += 1
        let myGen = dirLoadGeneration
        isLoadingEntries = true
        browserError = ""

        var ref = PanUrlParser.parse(raw)
        if ref == nil && ShareCommandResolver.looksLikeCommand(raw) {
            appendLog("[解析] 识别为分享口令，正在解析（长度 \(raw.count)）…")
            let cmdRes = await ShareCommandResolver.resolve(raw)
            guard myGen == dirLoadGeneration else { return }
            if cmdRes.success {
                shareUrlInput = cmdRes.url
                if !cmdRes.passcode.isEmpty && sharePasscodeInput.isEmpty {
                    sharePasscodeInput = cmdRes.passcode
                }
                ref = PanUrlParser.parse(cmdRes.url)
            } else {
                isLoadingEntries = false
                browserError = cmdRes.reason
                showIslandNotice(cmdRes.reason, level: .error)
                return
            }
        }

        guard var shareRef = ref else {
            isLoadingEntries = false
            browserError = "无法识别该链接，请确认是夸克 / UC / 阿里云盘 / 迅雷云盘的分享链接或口令"
            showIslandNotice("无法识别链接格式", level: .error)
            return
        }

        // Unified passcode priority: UI input takes precedence; URL passcode backfills empty UI box
        let resolvedPwd = PanUrlParser.resolvePasscode(explicitInput: sharePasscodeInput, parsed: shareRef)
        shareRef.passcode = resolvedPwd.effective
        if !resolvedPwd.backfilled.isEmpty && sharePasscodeInput.isEmpty {
            sharePasscodeInput = resolvedPwd.backfilled
        }

        browseMode = .shareLink
        activeShareRef = shareRef
        breadcrumbs = [BreadcrumbItem(id: shareRef.startFid, name: "\(shareRef.kind.shortName)分享根目录")]

        do {
            let provider = makeProvider(for: shareRef.kind)
            let items = try await provider.listShare(shareRef: shareRef, parentFid: shareRef.startFid)
            guard myGen == dirLoadGeneration && browseMode == .shareLink else { return }
            currentEntries = items
            selectedEntryIds = []
            isLoadingEntries = false

            let title = items.first?.name ?? shareRef.shareId
            recordHistory(shareRef: shareRef, title: title)
            appendLog("[解析] \(shareRef.kind.displayName) 分享解析成功（\(items.count) 项）")
        } catch {
            guard myGen == dirLoadGeneration else { return }
            isLoadingEntries = false
            browserError = error.localizedDescription
            showIslandNotice(error.localizedDescription, level: .error)
            appendLog("[解析] 失败：\(error.localizedDescription)")
        }
    }

    public func loadMyDrive(
        pan: PanKind,
        parentId: String = "0",
        folderName: String? = nil,
        forceRefresh: Bool = false,
        preserveBreadcrumbs: Bool = false,
        expectedGen: Int? = nil
    ) async {
        browseMode = .myDrive
        browsePan = pan
        settings.lastBrowsePanRaw = pan.rawValue

        guard settings.hasCredential(for: pan) else {
            currentEntries = []
            browserError = "尚未登录\(pan.displayName)，请先前往「登录」页完成登录"
            showIslandNotice("请先登录\(pan.displayName)", level: .warning)
            selectedTab = .login
            return
        }

        let myGen: Int
        if let expectedGen {
            myGen = expectedGen
        } else {
            dirLoadGeneration += 1
            myGen = dirLoadGeneration
        }

        if !preserveBreadcrumbs {
            if parentId == "0" || parentId.isEmpty {
                breadcrumbs = [BreadcrumbItem(id: "0", name: "\(pan.displayName)根目录")]
            } else if let name = folderName,
                      breadcrumbs.last?.id != parentId,
                      !breadcrumbs.contains(where: { $0.id == parentId }) {
                if breadcrumbs.isEmpty {
                    breadcrumbs = [BreadcrumbItem(id: "0", name: "\(pan.displayName)根目录")]
                }
                breadcrumbs.append(BreadcrumbItem(id: parentId, name: name))
            }
        }

        let cacheKey = "\(pan.keyName):\(settings.accountFingerprint(for: pan)):\(parentId)"
        if !forceRefresh, let cached = dirCache[cacheKey] {
            guard myGen == dirLoadGeneration && browseMode == .myDrive && browsePan == pan else { return }
            currentEntries = cached
            selectedEntryIds = []
            browserError = ""
            isLoadingEntries = false
            rememberCurrentDriveNav()
            return
        }

        isLoadingEntries = true
        browserError = ""
        do {
            let provider = makeProvider(for: pan)
            let items = try await provider.listOwnDir(parentId: parentId)
            guard myGen == dirLoadGeneration && browseMode == .myDrive && browsePan == pan else { return }
            dirCache[cacheKey] = items
            currentEntries = items
            selectedEntryIds = []
            isLoadingEntries = false
            rememberCurrentDriveNav()
        } catch {
            guard myGen == dirLoadGeneration && browseMode == .myDrive && browsePan == pan else { return }
            isLoadingEntries = false
            browserError = error.localizedDescription
            showIslandNotice(error.localizedDescription, level: .error)
        }
    }

    public func openFolder(_ entry: PanFileEntry) async {
        guard entry.isDir else { return }
        // Guard against duplicate clicks / infinite breadcrumb overlap
        guard breadcrumbs.last?.id != entry.fid, !breadcrumbs.contains(where: { $0.id == entry.fid }) else { return }

        dirLoadGeneration += 1
        let myGen = dirLoadGeneration

        if browseMode == .shareLink, let shareRef = activeShareRef {
            isLoadingEntries = true
            browserError = ""
            do {
                let provider = makeProvider(for: shareRef.kind)
                let items = try await provider.listShare(shareRef: shareRef, parentFid: entry.fid)
                guard myGen == dirLoadGeneration && browseMode == .shareLink else { return }
                breadcrumbs.append(BreadcrumbItem(id: entry.fid, name: entry.name))
                currentEntries = items
                selectedEntryIds = []
                isLoadingEntries = false
            } catch {
                guard myGen == dirLoadGeneration else { return }
                isLoadingEntries = false
                browserError = error.localizedDescription
                showIslandNotice(error.localizedDescription, level: .error)
            }
        } else {
            let pan = browsePan
            let prior = breadcrumbs
            if breadcrumbs.isEmpty {
                breadcrumbs = [BreadcrumbItem(id: "0", name: "\(pan.displayName)根目录")]
            }
            breadcrumbs.append(BreadcrumbItem(id: entry.fid, name: entry.name))
            await loadMyDrive(pan: pan, parentId: entry.fid, preserveBreadcrumbs: true, expectedGen: myGen)
            if !browserError.isEmpty && myGen == dirLoadGeneration {
                breadcrumbs = prior
            }
        }
    }

    /// Preserves exact `根目录 / A / B` breadcrumb path when clicking an intermediate ancestor (v2.5.1 fix).
    public func navigateToBreadcrumb(_ crumb: BreadcrumbItem) async {
        guard let idx = breadcrumbs.firstIndex(of: crumb) else { return }
        breadcrumbs = Array(breadcrumbs.prefix(idx + 1))
        dirLoadGeneration += 1
        let myGen = dirLoadGeneration

        if browseMode == .shareLink, let shareRef = activeShareRef {
            isLoadingEntries = true
            browserError = ""
            do {
                let items = try await makeProvider(for: shareRef.kind).listShare(shareRef: shareRef, parentFid: crumb.id)
                guard myGen == dirLoadGeneration && browseMode == .shareLink else { return }
                currentEntries = items
                selectedEntryIds = []
                isLoadingEntries = false
            } catch {
                guard myGen == dirLoadGeneration else { return }
                isLoadingEntries = false
                browserError = error.localizedDescription
            }
        } else {
            await loadMyDrive(pan: browsePan, parentId: crumb.id, preserveBreadcrumbs: true, expectedGen: myGen)
        }
    }

    public func deleteOwnFiles(_ entries: [PanFileEntry]) async {
        guard browseMode == .myDrive, !entries.isEmpty else { return }
        let pan = browsePan
        do {
            try await makeProvider(for: pan).deleteFiles(ids: entries.map(\.fid))
            showIslandNotice("已删除 \(entries.count) 个项目（已移入网盘回收站）", level: .success)
            let currentParent = breadcrumbs.last?.id ?? "0"
            invalidateProvider(for: pan)
            await loadMyDrive(pan: pan, parentId: currentParent, forceRefresh: true, preserveBreadcrumbs: true)
            await validateAccount(for: pan)
        } catch {
            showIslandNotice("删除失败：\(error.localizedDescription)", level: .error)
        }
    }

    // MARK: - Pending Link-Fetch Queue, Streaming Enqueue & Download Execution

    private func nextTaskGroupRef(preferredName: String? = nil) -> (id: String, name: String) {
        taskGroupSeq += 1
        let id = "grp-\(taskGroupSeq)-\(UUID().uuidString.prefix(6))"
        let name = preferredName?.isEmpty == false ? preferredName! : "下载任务 \(taskGroupSeq)"
        return (id, name)
    }

    public func enqueueDownload(entries: [PanFileEntry], transferFree: Bool = false) async {
        guard !entries.isEmpty else {
            showIslandNotice("请先勾选要下载的文件", level: .warning)
            return
        }

        let pan: PanKind = (browseMode == .shareLink) ? (activeShareRef?.kind ?? .quark) : browsePan
        let shareRef: PanShareRef? = (browseMode == .shareLink) ? activeShareRef : nil

        if !settings.hasCredential(for: pan) {
            showIslandNotice("请先登录\(pan.displayName)后再下载", level: .warning)
            selectedTab = .login
            return
        }

        // Show stage while expanding folders; NEVER spam Dynamic Island during link fetching!
        setIslandStage("正在统计文件…")
        var flatFiles: [PanFileEntry] = []
        let provider = makeProvider(for: pan)
        do {
            for entry in entries {
                if entry.isDir {
                    try await collectFilesRecursively(
                        provider: provider,
                        shareRef: shareRef,
                        folder: entry,
                        prefix: entry.name,
                        into: &flatFiles
                    )
                } else {
                    var copy = entry
                    copy.relativePath = entry.name
                    flatFiles.append(copy)
                }
            }
        } catch {
            clearIslandStage()
            showIslandNotice("展开目录失败：\(error.localizedDescription)", level: .error)
            return
        }
        clearIslandStage()

        guard !flatFiles.isEmpty else {
            showIslandNotice("所选目录中没有可下载的文件", level: .warning)
            return
        }

        // Pre-download disk space check (v2.4.5)
        let totalRequestedBytes = flatFiles.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let spaceCheck = DiskSpaceChecker.checkSpace(forPath: settings.downloadDir, requiredBytes: totalRequestedBytes)
        if !spaceCheck.ok, let avail = spaceCheck.available {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "目标磁盘可用空间不足"
            alert.informativeText = "本次需要约 \(FormatUtil.size(totalRequestedBytes))，当前可用空间仅 \(FormatUtil.size(avail))。是否仍要加入队列？"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "仍然开始")
            if alert.runModal() == .alertFirstButtonReturn {
                return
            }
        }

        // Per-task independent concurrency (v2.5.1: fixes Quark 512 -> 256 bug!)
        let perFileCap = settings.threads(for: pan)
        let allocations = ThreadAllocator.allocate(
            sizes: flatFiles.map(\.size),
            perFileCap: perFileCap,
            budget: PanConnBudget.budgetFor(pan),
            minPerFile: ThreadAllocator.minPerFile,
            concurrency: settings.concurrentTasks
        )

        var reservedPaths = Set(tasks.map(\.destinationPath))
        let fingerprint = settings.accountFingerprint(for: pan)
        let accId = accountStatus[pan]?.accountId ?? ""
        let groupRef = nextTaskGroupRef(preferredName: flatFiles.count == 1 ? flatFiles[0].name : nil)
        var createdTasks: [DownloadTaskItem] = []

        for (idx, file) in flatFiles.enumerated() {
            let rel = file.relativePath.isEmpty ? file.name : file.relativePath
            let rawDest = PathUtil.safeDestinationPath(baseDir: settings.downloadDir, relativePath: rel)
            let dest = PathUtil.deduplicatePath(rawDest, reserved: reservedPaths)
            reservedPaths.insert(dest)

            let item = DownloadTaskItem(
                panKind: pan,
                accountFingerprint: fingerprint,
                accountId: accId,
                fileEntry: file,
                shareRef: shareRef,
                isTransferFree: transferFree && pan.supportsTransferFree && shareRef != nil,
                destinationPath: dest,
                targetConnections: allocations[idx],
                taskGroupId: groupRef.id,
                taskGroupName: groupRef.name,
                isPlaceholder: true
            )
            item.state = .waitingLink
            item.statusDetail = "等待取链…"
            createdTasks.append(item)
        }

        selectedTab = .tasks
        showIslandQueued(files: createdTasks.count, totalBytes: totalRequestedBytes)

        // Stream-insert in batches of 40 so thousands of tasks never freeze the UI (v2.5.1)
        suppressPendingSync = true
        for start in stride(from: 0, to: createdTasks.count, by: Self.pendingRowBatchSize) {
            let end = min(start + Self.pendingRowBatchSize, createdTasks.count)
            let slice = Array(createdTasks[start..<end])
            tasks.insert(contentsOf: slice.reversed(), at: 0)
            for item in slice {
                upsertPendingRecordInMemory(for: item)
            }
            if end < createdTasks.count {
                await Task.yield()
            }
        }
        suppressPendingSync = false
        PendingStore.save(pendingRecords)

        // Launch watermark-gated pipeline: each task acquires scheduler slot BEFORE link fetch
        for item in createdTasks {
            launchTask(item)
        }
    }

    private func collectFilesRecursively(
        provider: PanProvider,
        shareRef: PanShareRef?,
        folder: PanFileEntry,
        prefix: String,
        into out: inout [PanFileEntry]
    ) async throws {
        let children: [PanFileEntry]
        if let shareRef {
            children = try await provider.listShare(shareRef: shareRef, parentFid: folder.fid)
        } else {
            children = try await provider.listOwnDir(parentId: folder.fid)
        }
        for child in children {
            let rel = prefix.isEmpty ? child.name : "\(prefix)/\(child.name)"
            if child.isDir {
                try await collectFilesRecursively(provider: provider, shareRef: shareRef, folder: child, prefix: rel, into: &out)
            } else {
                var copy = child
                copy.relativePath = rel
                out.append(copy)
            }
        }
    }

    public func launchTask(_ item: DownloadTaskItem, isManualRetry: Bool = false) {
        if isManualRetry {
            autoRetryRoundsByDest[item.destinationPath] = 0
        }
        item.pauseRequested = false
        item.failedAt = nil
        if item.isPlaceholder {
            item.state = .waitingLink
            item.phaseText = ""
            item.statusDetail = "等待取链…"
        } else {
            item.state = .queued
            item.statusDetail = "排队等待中…"
        }
        updateBackgroundGuards()

        Task { @MainActor [weak self, item] in
            guard let self else { return }
            await self.scheduler.acquireSlot(for: item.id)
            await self.scheduler.enterDisk(for: item.id, destinationPath: item.destinationPath)
            defer {
                Task {
                    await self.scheduler.unregisterActiveDownloader(for: item.id)
                    await self.scheduler.leaveDisk(for: item.id)
                    await self.scheduler.releaseSlot(for: item.id)
                }
            }

            if item.state == .cancelled || item.pauseRequested || item.deletePending { return }

            // Link fetch phase (in-place transition from `等待取链` -> `正在取链` -> `下载中`)
            item.state = .waitingLink
            item.phaseText = "正在取链"
            item.statusDetail = "正在获取直链…"

            let provider = self.makeProvider(for: item.panKind)
            var resolvedUrl = ""
            var headers = self.buildDownloadHeaders(for: item.panKind)
            var resolvedLink: DownloadLink? = nil

            do {
                let link = try await self.resolveLinkWithSavedFid(for: item, provider: provider)
                resolvedLink = link
                resolvedUrl = link.downloadUrl
                item.storedId = link.storedId
                item.storedFileId = link.storedFileId
                item.storedIdIsFolder = link.storedIdIsFolder
                item.reusedStoredId = link.reusedStoredId
                if let sf = LinkPick.savedFidOf(storedFileId: link.storedFileId, storedId: link.storedId, storedIdIsFolder: link.storedIdIsFolder) {
                    item.savedFid = sf
                }
                if let cleanId = LinkPick.cleanupIdOf(storedId: link.storedId, storedFileId: link.storedFileId, reusedStoredId: link.reusedStoredId) {
                    self.cleanupJournal.noteStored(panKind: item.panKind, storedId: cleanId)
                }
                if item.totalBytes <= 0 && link.size > 0 {
                    item.totalBytes = link.size
                }
                let snap = LinkSnapshot.pack(url: resolvedUrl, headers: headers)
                if !snap.isEmpty {
                    item.linkSnapshot = snap
                }
            } catch {
                // Fallback to encrypted LinkSnapshot (in PendingTaskRecord or .geziresume) if link fetch fails!
                let fallbackEnc = !item.linkSnapshot.isEmpty
                    ? item.linkSnapshot
                    : (FileResumeStore.load(for: item.destinationPath)?.linkSnapshot ?? "")
                if let payload = LinkSnapshot.unpack(fallbackEnc) {
                    resolvedUrl = payload.url
                    let savedHdrs = payload.toHeaders()
                    if !savedHdrs.isEmpty { headers = savedHdrs }
                    self.appendLog("[\(item.fileName)] 重新取链失败（\(error.localizedDescription)），已回退加密缓存直链继续续传")
                } else {
                    item.phaseText = ""
                    item.state = .failed
                    item.failedAt = Date()
                    item.statusDetail = error.localizedDescription
                    self.appendLog("[\(item.fileName)] 获取直链失败：\(error.localizedDescription)")
                    self.savePendingRecord(for: item)
                    self.updateBackgroundGuards()
                    return
                }
            }

            if item.state == .cancelled || item.pauseRequested || item.deletePending {
                item.phaseText = ""
                if item.pauseRequested {
                    item.state = .paused
                    item.statusDetail = "已暂停"
                    self.savePendingRecord(for: item)
                }
                self.updateBackgroundGuards()
                return
            }

            // Compute effective concurrency respecting physical-disk HDD cap
            let effectiveConns = await self.scheduler.effectiveConnections(
                requested: self.settings.threads(for: item.panKind),
                destinationPath: item.destinationPath,
                hddCap: self.settings.hddMaxConcurrency
            )
            item.attachResolvedDownload(targetConnections: effectiveConns, totalBytes: item.totalBytes)

            let sourceKey = SourceKeyRule.build(size: item.totalBytes, panKind: item.panKind, fid: item.fileEntry.fid)
            let spec = DownloadJobSpec(
                id: item.id,
                panKind: item.panKind,
                fileName: item.fileName,
                destinationPath: item.destinationPath,
                initialUrl: resolvedUrl,
                expectedSize: item.totalBytes,
                sourceKey: sourceKey,
                headers: headers,
                maxConnections: effectiveConns,
                hddMaxConnections: self.settings.hddMaxConcurrency,
                strictVerify: self.settings.strictVerify,
                useSystemProxy: self.settings.useSystemProxy,
                expectedMd5: resolvedLink?.md5 ?? item.fileEntry.md5,
                expectedSha1: resolvedLink?.sha1 ?? item.fileEntry.sha1,
                expectedSha256: resolvedLink?.sha256 ?? item.fileEntry.sha256,
                protocolMode: self.settings.protocolMode(for: item.panKind),
                memoryBufferBytes: Int64(max(0, self.settings.memoryBufferMB)) * 1024 * 1024,
                initialLinkSnapshot: item.linkSnapshot,
                forceHdd: self.settings.diskMediaOverride.forcedDiskKind.map { $0 == .hdd }
            )

            let downloader = FusionDownloader(
                spec: spec,
                refreshLink: { [weak self, item] in
                    guard let self else { throw PanApiError("应用已关闭") }
                    let freshProvider = await MainActor.run { self.makeProvider(for: item.panKind) }
                    let freshLink = try await self.resolveLinkWithSavedFid(for: item, provider: freshProvider)
                    await MainActor.run {
                        if let sid = freshLink.storedId, !sid.isEmpty { item.storedId = sid }
                        if let sfid = freshLink.storedFileId, !sfid.isEmpty { item.storedFileId = sfid }
                        item.storedIdIsFolder = freshLink.storedIdIsFolder
                        if let rsid = freshLink.reusedStoredId, !rsid.isEmpty { item.reusedStoredId = rsid }
                        if let sf = LinkPick.savedFidOf(storedFileId: freshLink.storedFileId, storedId: freshLink.storedId, storedIdIsFolder: freshLink.storedIdIsFolder) {
                            item.savedFid = sf
                        }
                        if let cleanId = LinkPick.cleanupIdOf(storedId: freshLink.storedId, storedFileId: freshLink.storedFileId, reusedStoredId: freshLink.reusedStoredId) {
                            self.cleanupJournal.noteStored(panKind: item.panKind, storedId: cleanId)
                        }
                        let snap = LinkSnapshot.pack(url: freshLink.downloadUrl, headers: self.buildDownloadHeaders(for: item.panKind))
                        if !snap.isEmpty { item.linkSnapshot = snap }
                        self.savePendingRecord(for: item)
                    }
                    return freshLink.downloadUrl
                },
                onProgress: { [weak item] snap in
                    Task { @MainActor in
                        guard let item, item.state == .downloading else { return }
                        if snap.downloadedBytes > item.downloadedBytes {
                            item.lastProgressAt = Date()
                        }
                        item.downloadedBytes = snap.downloadedBytes
                        if snap.totalBytes > 0 { item.totalBytes = snap.totalBytes }
                        item.speedBps = snap.speedBps
                        item.displaySpeedBps = snap.displaySpeedBps > 0 ? snap.displaySpeedBps : snap.speedBps
                        item.peakSpeedBps = max(item.peakSpeedBps, snap.peakSpeedBps)
                        item.activeConnections = snap.activeConnections
                        item.targetConnections = snap.targetConnections
                        item.laneProgress = snap.laneProgress
                        item.phaseText = snap.phase
                        if !snap.protocolLabel.isEmpty { item.protocolLabel = snap.protocolLabel }
                    }
                },
                onLog: { [weak self] msg in
                    Task { @MainActor in self?.appendLog(msg) }
                }
            )

            await self.scheduler.registerActiveDownloader(downloader, for: item.id)
            item.activeDownloader = downloader
            item.state = .downloading
            item.phaseText = ""
            item.statusDetail = ""
            item.lastProgressAt = Date()
            self.savePendingRecord(for: item)
            self.updateBackgroundGuards()

            let outcome = await downloader.run()
            item.activeDownloader = nil
            item.speedBps = 0
            item.displaySpeedBps = 0
            item.activeConnections = 0
            item.phaseText = ""

            switch outcome {
            case .completed(let total, let peak, let verifyDetail):
                item.resetOnCompletion(total: total, peak: peak, verifyDetail: verifyDetail)
                self.autoRetryRoundsByDest.removeValue(forKey: item.destinationPath)
                self.removePendingRecord(forPath: item.destinationPath)
                self.recordCompleted(item)
                self.recordAdvisorSample(pan: item.panKind, threads: item.targetConnections, peakBps: item.peakSpeedBps, stalled: false, completed: true)
                await self.cleanupTempTransferIfNeeded(item: item)

            case .paused(let downloaded, let total):
                item.downloadedBytes = downloaded
                if total > 0 { item.totalBytes = total }
                item.state = .paused
                item.statusDetail = "已暂停（进度已保存）"
                self.savePendingRecord(for: item)

            case .cancelled:
                item.state = .cancelled
                item.statusDetail = "已取消并清理本地残留"
                self.removePendingRecord(forPath: item.destinationPath)
                await self.cleanupTempTransferIfNeeded(item: item)

            case .failed(let reason, let stalled):
                let retryable = RetryPolicy.isRetryableFailure(reason)
                item.failedAt = retryable ? Date() : nil
                // Non-terminal resumable pause on connection failure so 3-min x 2 auto-retry can pick it up
                item.state = retryable ? .paused : .failed
                item.statusDetail = retryable ? "未完成，进度已保留（可继续/自动重试）：\(reason)" : reason
                self.savePendingRecord(for: item)
                self.recordAdvisorSample(pan: item.panKind, threads: item.targetConnections, peakBps: item.peakSpeedBps, stalled: stalled, completed: false)
                if !retryable {
                    await self.cleanupTempTransferIfNeeded(item: item)
                }
            }

            self.updateBackgroundGuards()
        }
    }

    /// Serialized per-`fid|dest` link resolution with `SavedFid` reuse (prevents duplicate transfers on resume/refresh).
    private func resolveLinkWithSavedFid(for item: DownloadTaskItem, provider: PanProvider) async throws -> DownloadLink {
        let key = "\(item.fileEntry.fid)|\(item.destinationPath)"
        let savedFid = item.savedFid
        let fileEntry = item.fileEntry
        let shareRef = item.shareRef
        let isTransferFree = item.isTransferFree

        return try await linkRefreshSerializer.run(key: key) {
            if let sf = savedFid, !sf.isEmpty {
                let ownEntry = PanFileEntry(fid: sf, name: fileEntry.name, size: fileEntry.size)
                if let ownLinks = try? await provider.getOwnDownloadLinks(files: [ownEntry]),
                   let first = LinkPick.firstUsable(ownLinks) {
                    var reused = first
                    reused.storedFileId = sf
                    return reused
                }
            }

            let links: [DownloadLink]
            if let shareRef {
                links = try await provider.getShareDownloadLinks(
                    shareRef: shareRef,
                    files: [fileEntry],
                    transferFree: isTransferFree
                )
            } else {
                links = try await provider.getOwnDownloadLinks(files: [fileEntry])
            }
            guard let first = LinkPick.firstUsable(links) else {
                throw PanApiError("未返回有效下载直链")
            }
            return first
        }
    }

    private func buildDownloadHeaders(for kind: PanKind) -> [String: String] {
        let profile = PanClientProfile.for(kind)
        var hdrs: [String: String] = [
            "User-Agent": profile.downloadUserAgent,
            "Referer": profile.referer,
            "Origin": profile.origin,
        ]
        profile.applyHeaders(to: &hdrs)
        if kind == .quark && !settings.quarkCookie.isEmpty {
            hdrs["Cookie"] = settings.quarkCookie
        } else if kind == .uc && !settings.ucCookie.isEmpty {
            hdrs["Cookie"] = settings.ucCookie
        }
        return hdrs
    }

    private func cleanupTempTransferIfNeeded(item: DownloadTaskItem) async {
        guard settings.autoCleanTransfer else { return }
        guard let cleanId = LinkPick.cleanupIdOf(storedId: item.storedId, storedFileId: item.storedFileId, reusedStoredId: item.reusedStoredId) else {
            return
        }
        item.storedId = nil
        item.storedFileId = nil
        await makeProvider(for: item.panKind).cleanupStored(ids: [cleanId])
        cleanupJournal.forgetStored(panKind: item.panKind, ids: [cleanId])
        appendLog("[\(item.fileName)] 已清理云盘临时转存副本", isDetail: true)
    }

    // MARK: - Task Controls

    public func pauseTask(_ item: DownloadTaskItem) {
        item.pauseRequested = true
        item.speedBps = 0
        item.displaySpeedBps = 0
        item.activeDownloader?.pause()
        if item.state == .queued || item.state == .waitingLink {
            item.state = .paused
            item.phaseText = ""
            item.statusDetail = "已暂停"
            savePendingRecord(for: item)
        }
        updateBackgroundGuards()
    }

    public func resumeTask(_ item: DownloadTaskItem) {
        guard item.state == .paused || item.state == .failed else { return }
        launchTask(item, isManualRetry: true)
    }

    public func cancelTask(_ item: DownloadTaskItem) {
        item.deletePending = true
        deletedPendingDests[item.destinationPath] = Date().addingTimeInterval(60)
        if let dl = item.activeDownloader {
            dl.cancel()
        } else {
            item.state = .cancelled
            FileResumeStore.clear(for: item.destinationPath)
            try? FileManager.default.removeItem(atPath: item.destinationPath)
            removePendingRecord(forPath: item.destinationPath)
        }
        tasks.removeAll { $0.id == item.id }
        updateBackgroundGuards()
    }

    public func removeTaskRow(_ item: DownloadTaskItem) {
        if item.state == .downloading || item.state == .preparing {
            item.activeDownloader?.cancel()
        }
        tasks.removeAll { $0.id == item.id }
        updateBackgroundGuards()
    }

    public func clearCompletedTasks() {
        tasks.removeAll { $0.state == .completed }
    }

    public func togglePauseResumeAll() {
        let running = tasks.filter { [.waitingLink, .queued, .preparing, .downloading].contains($0.state) }
        if !running.isEmpty {
            for t in running { pauseTask(t) }
            showIslandNotice("已暂停全部任务", level: .info)
        } else {
            let paused = tasks.filter { $0.state == .paused }
            for t in paused { resumeTask(t) }
            if !paused.isEmpty { showIslandNotice("已恢复 \(paused.count) 个任务", level: .info) }
        }
    }

    // MARK: - Export Direct Links

    public func exportDirectLinks(for entries: [PanFileEntry], transferFree: Bool = true) async {
        let files = entries.filter { !$0.isDir }
        guard !files.isEmpty else {
            showIslandNotice("请选择文件（不支持直接导出文件夹直链）", level: .warning)
            return
        }
        let pan: PanKind = (browseMode == .shareLink) ? (activeShareRef?.kind ?? .quark) : browsePan
        guard settings.hasCredential(for: pan) else {
            showIslandNotice("请先登录\(pan.displayName)", level: .warning)
            selectedTab = .login
            return
        }

        setIslandStage("正在提取直链…")
        defer { clearIslandStage() }
        let provider = makeProvider(for: pan)
        do {
            let links: [DownloadLink]
            if browseMode == .shareLink, let ref = activeShareRef {
                links = try await provider.getShareDownloadLinks(shareRef: ref, files: files, transferFree: transferFree && pan.supportsTransferFree)
            } else {
                links = try await provider.getOwnDownloadLinks(files: files)
            }
            exportModalPan = pan
            exportModalItems = links.map { LinkExporter.Item(url: $0.downloadUrl, outputPath: $0.name, size: $0.size) }
            showExportSheet = true
        } catch {
            showIslandNotice("提取直链失败：\(error.localizedDescription)", level: .error)
        }
    }

    // MARK: - Pending Resume Tasks (In-Place Attach, Tombstone Discard & Account Check)

    private func isTombstoned(_ destPath: String) -> Bool {
        guard let until = deletedPendingDests[destPath] else { return false }
        if Date() > until {
            deletedPendingDests.removeValue(forKey: destPath)
            return false
        }
        return true
    }

    private func upsertPendingRecordInMemory(for item: DownloadTaskItem) {
        guard !isTombstoned(item.destinationPath) else { return }
        let rec = item.toPendingRecord()
        if let idx = pendingRecords.firstIndex(where: { $0.destinationPath == rec.destinationPath }) {
            pendingRecords[idx] = rec
        } else {
            pendingRecords.insert(rec, at: 0)
        }
    }

    private func savePendingRecord(for item: DownloadTaskItem) {
        guard !isTombstoned(item.destinationPath) else { return }
        upsertPendingRecordInMemory(for: item)
        if !suppressPendingSync {
            PendingStore.save(pendingRecords)
        }
    }

    private func removePendingRecord(forPath path: String) {
        pendingRecords.removeAll { $0.destinationPath == path }
        if !suppressPendingSync {
            PendingStore.save(pendingRecords)
        }
    }

    /// Evaluates whether a pending record belongs to the currently signed-in account of its pan.
    public enum PendingAccountMatch: Equatable {
        case matched
        case notLoggedIn
        case mismatched
    }

    public func pendingAccountMatch(for rec: PendingTaskRecord) -> PendingAccountMatch {
        guard settings.hasCredential(for: rec.panKind) else { return .notLoggedIn }
        let currentFp = settings.accountFingerprint(for: rec.panKind)
        if AccountIdentity.comparable(rec.accountFingerprint, currentFp) {
            return AccountIdentity.isSameAccount(rec.accountFingerprint, currentFp) ? .matched : .mismatched
        }
        return .matched
    }

    public func resumePendingRecords(_ selected: [PendingTaskRecord], allowAccountMismatch: Bool = false) {
        guard !selected.isEmpty else { return }
        let existingGroup = selected.compactMap { rec in
            tasks.first(where: { $0.destinationPath == rec.destinationPath })
        }.first
        let groupRef: (id: String, name: String) = existingGroup.map { ($0.taskGroupId, $0.taskGroupName) }
            ?? nextTaskGroupRef(preferredName: "续传任务（\(selected.count)项）")

        var toLaunch: [DownloadTaskItem] = []

        for rec in selected {
            let match = pendingAccountMatch(for: rec)
            if match == .mismatched && !allowAccountMismatch {
                appendLog("[\(rec.fileName)] 提示：当前\(rec.panKind.displayName)账号与原任务不一致，将优先尝试缓存直链续传")
            }

            // In-place attach if already present in live task list (prevents duplicates!)
            if let existing = tasks.first(where: { $0.destinationPath == rec.destinationPath }) {
                if [.downloading, .preparing, .queued].contains(existing.state) {
                    continue
                }
                existing.savedFid = rec.savedFid ?? existing.savedFid
                if !rec.linkSnapshot.isEmpty { existing.linkSnapshot = rec.linkSnapshot }
                existing.isPlaceholder = true
                existing.state = .waitingLink
                existing.phaseText = ""
                existing.statusDetail = "等待取链…"
                toLaunch.append(existing)
                continue
            }

            let item = DownloadTaskItem(
                panKind: rec.panKind,
                accountFingerprint: rec.accountFingerprint,
                accountId: rec.accountId,
                fileEntry: rec.fileEntry,
                shareRef: rec.shareRef,
                isTransferFree: rec.isTransferFree,
                destinationPath: rec.destinationPath,
                targetConnections: settings.threads(for: rec.panKind),
                taskGroupId: rec.taskGroupId.isEmpty ? groupRef.id : rec.taskGroupId,
                taskGroupName: rec.taskGroupName.isEmpty ? groupRef.name : rec.taskGroupName,
                isPlaceholder: true
            )
            item.downloadedBytes = rec.downloadedBytes
            item.totalBytes = rec.totalBytes
            item.savedFid = rec.savedFid
            item.linkSnapshot = rec.linkSnapshot
            item.state = .waitingLink
            item.statusDetail = "等待取链…"
            toLaunch.append(item)
        }

        selectedTab = .tasks
        Task { @MainActor in
            let brandNew = toLaunch.filter { item in !tasks.contains(where: { $0.id == item.id }) }
            for start in stride(from: 0, to: brandNew.count, by: Self.pendingRowBatchSize) {
                let end = min(start + Self.pendingRowBatchSize, brandNew.count)
                tasks.insert(contentsOf: Array(brandNew[start..<end]).reversed(), at: 0)
                if end < brandNew.count { await Task.yield() }
            }
            for item in toLaunch {
                launchTask(item, isManualRetry: true)
            }
            showIslandNotice("已恢复 \(toLaunch.count) 个未完成任务", level: .success)
        }
    }

    /// Safe discard: tombstones destinations, cancels/removes live rows FIRST, then retries file unlink.
    public func discardPendingRecords(_ selected: [PendingTaskRecord]) {
        guard !selected.isEmpty else { return }
        let expiry = Date().addingTimeInterval(60)
        var pathsToDelete: [(dest: String, hadResume: Bool)] = []

        for rec in selected {
            deletedPendingDests[rec.destinationPath] = expiry
            let hasResumeFile = FileManager.default.fileExists(atPath: FileResumeStore.statePath(for: rec.destinationPath))
            let matchingLive = tasks.filter { $0.destinationPath == rec.destinationPath }
            let hadActiveIncomplete = !matchingLive.isEmpty && matchingLive.allSatisfy { $0.state != .completed }
            for live in matchingLive {
                live.deletePending = true
                live.activeDownloader?.cancel()
                live.state = .cancelled
            }
            tasks.removeAll { $0.destinationPath == rec.destinationPath }
            pathsToDelete.append((rec.destinationPath, hasResumeFile || hadActiveIncomplete))
            pendingRecords.removeAll { $0.destinationPath == rec.destinationPath }
        }
        PendingStore.save(pendingRecords)
        updateBackgroundGuards()

        Task.detached {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let fm = FileManager.default
            for entry in pathsToDelete {
                FileResumeStore.clear(for: entry.dest)
                guard entry.hadResume else { continue }
                for _ in 0..<6 {
                    if !fm.fileExists(atPath: entry.dest) { break }
                    do {
                        try fm.removeItem(atPath: entry.dest)
                        break
                    } catch {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
            }
        }
        showIslandNotice("已丢弃并清理 \(selected.count) 个未完成任务", level: .info)
    }

    // MARK: - History & Favorites

    private func recordHistory(shareRef: PanShareRef, title: String) {
        history.removeAll { $0.shareRef.kind == shareRef.kind && $0.shareRef.shareId == shareRef.shareId }
        var entry = HistoryEntry(shareRef: shareRef, title: title)
        entry.probeStatus = .alive
        entry.probeCheckedAt = Date()
        history.insert(entry, at: 0)
        HistoryStore.save(history)
    }

    public func renameHistory(_ id: UUID, to newTitle: String) {
        let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let idx = history.firstIndex(where: { $0.id == id }) else { return }
        history[idx].title = t
        HistoryStore.save(history)
    }

    public func deleteHistory(_ id: UUID) {
        history.removeAll { $0.id == id }
        HistoryStore.save(history)
    }

    public func addFavorite(title: String, shareRef: PanShareRef, entry: PanFileEntry? = nil) {
        if favorites.count >= FavoriteStore.maxItems {
            showIslandNotice("收藏夹已满（最多 \(FavoriteStore.maxItems) 条）", level: .warning)
            return
        }
        let item = FavoriteItem(title: title, shareRef: shareRef, targetEntry: entry)
        favorites.insert(item, at: 0)
        favorites = FavoriteStore.sanitize(favorites)
        FavoriteStore.save(favorites)
        showIslandNotice("已收藏：\(title)", level: .success)
    }

    public func renameFavorite(_ id: UUID, to newTitle: String) {
        let t = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let idx = favorites.firstIndex(where: { $0.id == id }) else { return }
        favorites[idx].title = t
        FavoriteStore.save(favorites)
    }

    public func deleteFavorite(_ id: UUID) {
        favorites.removeAll { $0.id == id }
        FavoriteStore.save(favorites)
    }

    /// Probes all history & favorite share links (only confirmed `.invalid` is persisted).
    public func probeHistoryAndFavorites() async {
        let now = Date()
        for i in history.indices {
            if let last = history[i].probeCheckedAt, now.timeIntervalSince(last) < 3600 { continue }
            let res = await makeProvider(for: history[i].shareRef.kind).probeShare(shareRef: history[i].shareRef)
            if res.status == .alive || res.status == .invalid {
                history[i].probeStatus = res.status
                history[i].probeCheckedAt = now
            }
        }
        HistoryStore.save(history)

        for i in favorites.indices {
            if let last = favorites[i].probeCheckedAt, now.timeIntervalSince(last) < 3600 { continue }
            let res = await makeProvider(for: favorites[i].shareRef.kind).probeShare(shareRef: favorites[i].shareRef)
            if res.status == .alive || res.status == .invalid {
                favorites[i].probeStatus = res.status
                favorites[i].probeCheckedAt = now
            }
        }
        FavoriteStore.save(favorites)
    }

    // MARK: - Completed, Advisor, Updates & Independent Update Download

    private func recordCompleted(_ item: DownloadTaskItem) {
        completedRecords.insert(CompletedRecord(
            panKind: item.panKind,
            fileName: item.fileName,
            destinationPath: item.destinationPath,
            totalBytes: item.totalBytes,
            peakBps: item.peakSpeedBps
        ), at: 0)
        CompletedStore.save(completedRecords)
    }

    private func recordAdvisorSample(pan: PanKind, threads: Int, peakBps: Int64, stalled: Bool, completed: Bool) {
        advisorSamples.append(AdvisorSample(
            panKind: pan,
            threads: threads,
            peakBps: peakBps,
            stalled: stalled,
            completed: completed
        ))
        AdvisorStore.save(advisorSamples)
    }

    /// Checks for updates with 10-minute throttle recording attempt time BEFORE network call (v2.5.1).
    public func checkForUpdates(manual: Bool) async {
        if !manual, let last = settings.lastUpdateCheckAt, Date().timeIntervalSince(last) < Self.updateThrottleSeconds {
            if let cached = UpdateVersion.parse(settings.cachedLatestTag), cached > GitHubReleaseChecker.currentVersion {
                hasUnseenUpdate = (settings.ignoredVersionTag != settings.cachedLatestTag)
            }
            return
        }

        // Record attempt time BEFORE network call so failures also respect 10-minute throttle
        settings.lastUpdateCheckAt = Date()

        let checker = GitHubReleaseChecker()
        guard let rel = await checker.findLatest() else {
            if manual {
                setUpdateInlineStatus("检查更新失败（网络波动或 GitHub 限流），请稍后重试")
                showIslandNotice("检查更新失败，请稍后重试或前往 GitHub Releases 查看", level: .warning)
            }
            return
        }

        settings.cachedLatestTag = rel.tagName
        latestRelease = rel

        if rel.version > GitHubReleaseChecker.currentVersion {
            hasUnseenUpdate = true
            if manual || settings.ignoredVersionTag != rel.tagName {
                showUpdateSheet = true
            }
            if !manual && settings.ignoredVersionTag != rel.tagName {
                notifyToast.show(title: "发现新版本 \(rel.tagName)", message: "点击查看更新日志并下载安装包", kind: .info, themeMode: settings.themeMode) { [weak self] in
                    self?.showUpdateSheet = true
                }
            }
        } else if manual {
            hasUnseenUpdate = false
            setUpdateInlineStatus("当前已是最新版本 v\(GitHubReleaseChecker.currentVersion)")
            showIslandNotice("当前已是最新版本 v\(GitHubReleaseChecker.currentVersion)", level: .success)
        }
    }

    private func setUpdateInlineStatus(_ text: String) {
        updateInlineClearTask?.cancel()
        updateCheckInlineStatus = text
        updateInlineClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if !Task.isCancelled {
                self?.updateCheckInlineStatus = ""
            }
        }
    }

    public func startUpdateDownload(source: UpdateDownloadSource) {
        guard let rel = latestRelease else { return }
        let qClient = settings.hasCredential(for: .quark) ? (makeProvider(for: .quark) as? QuarkClient) : nil

        updateDownloader.start(
            release: rel,
            source: source,
            downloadDir: settings.downloadDir,
            quarkClient: qClient,
            quarkCookie: settings.quarkCookie,
            quarkThreads: settings.threads(for: .quark),
            useSystemProxy: settings.useSystemProxy,
            journal: cleanupJournal,
            onState: { [weak self] state in
                guard let self else { return }
                self.updateDownload = state
                // Mirror progress to Dynamic Island when update sheet is closed
                if !self.showUpdateSheet {
                    switch state.phase {
                    case .resolving(let msg):
                        self.island = IslandState(mode: .updateProgress(version: state.versionTag, percent: 0, speedBps: 0, phase: msg))
                    case .downloading:
                        self.island = IslandState(mode: .updateProgress(version: state.versionTag, percent: state.progressFraction, speedBps: state.speedBps, phase: "正在下载更新包"))
                    case .completed(let path):
                        self.island = IslandState(mode: .updateDone(path: path, fileName: state.fileName))
                        self.scheduleIslandDismiss(after: 20.0)
                    case .failed(let msg):
                        self.showIslandNotice("更新包下载失败：\(msg)", level: .error)
                    case .cancelled, .idle:
                        if case .updateProgress = self.island?.mode { self.island = nil }
                    }
                } else if case .completed(let path) = state.phase {
                    self.island = IslandState(mode: .updateDone(path: path, fileName: state.fileName))
                    self.scheduleIslandDismiss(after: 20.0)
                }
            },
            onLog: { [weak self] msg in
                self?.appendLog(msg)
            }
        )
    }

    public func cancelUpdateDownload() {
        updateDownloader.cancel()
        updateDownload = nil
        if case .updateProgress = island?.mode {
            island = nil
        }
    }

    // MARK: - Background Timers (Smoothed Speed, 3-Min Auto-Retry, Clipboard & Sleep)

    private func updateBackgroundGuards() {
        let active = activeDownloadCount
        sleepGuard.setActive(settings.preventSleepWhileDownloading && active > 0)
        trayManager.updateTitle(activeCount: active, totalSpeedBps: totalSmoothedSpeedBps)
    }

    private func startMetricsAndAutoRetryTimers() {
        // 1-second smoothed speed & stall zeroing timer (excludes paused and phase-busy tasks)
        metricsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                var sum: Double = 0
                for t in self.tasks {
                    if t.state == .downloading && t.phaseText.isEmpty {
                        if now.timeIntervalSince(t.lastProgressAt) >= 5.0 {
                            t.displaySpeedBps = 0
                        }
                        sum += max(0, t.displaySpeedBps)
                    } else if t.displaySpeedBps != 0 {
                        t.displaySpeedBps = 0
                    }
                }
                self.totalSmoothedSpeedBps = sum
                if sum > 0 || !self.speedHistorySamples.isEmpty {
                    self.speedHistorySamples.append(sum)
                    if self.speedHistorySamples.count > 60 {
                        self.speedHistorySamples.removeFirst(self.speedHistorySamples.count - 60)
                    }
                    if sum == 0 && self.activeDownloadCount == 0 && self.speedHistorySamples.allSatisfy({ $0 == 0 }) {
                        self.speedHistorySamples.removeAll()
                    }
                }
                self.trayManager.updateTitle(activeCount: self.activeDownloadCount, totalSpeedBps: sum)
            }
        }

        // 30-second background scanner for delayed connection-failure auto-retry (3 min x 2 rounds)
        autoRetryTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                for item in self.tasks where item.state == .paused && !item.pauseRequested {
                    guard let failedAt = item.failedAt else { continue }
                    let rounds = self.autoRetryRoundsByDest[item.destinationPath] ?? 0
                    let retryable = RetryPolicy.isRetryableFailure(item.statusDetail)
                    if AutoRetryPolicy.shouldRetry(retryable: retryable, roundsDone: rounds, sinceFailure: now.timeIntervalSince(failedAt)) {
                        self.autoRetryRoundsByDest[item.destinationPath] = rounds + 1
                        self.appendLog("[\(item.fileName)] 连接失败后 3 分钟自动重试（第 \(rounds + 1)/\(AutoRetryPolicy.maxRounds) 轮）")
                        self.launchTask(item, isManualRetry: false)
                    }
                }
            }
        }
    }

    private func startClipboardMonitor() {
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.settings.clipboardMonitor else { return }
                let pb = NSPasteboard.general
                guard pb.changeCount != self.lastClipboardChangeCount else { return }
                self.lastClipboardChangeCount = pb.changeCount
                guard let str = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !str.isEmpty,
                      str != self.shareUrlInput else { return }
                if let ref = PanUrlParser.parse(str) {
                    self.shareUrlInput = str
                    self.sharePasscodeInput = ref.passcode
                    self.showIslandNotice("已识别剪贴板\(ref.kind.displayName)链接，正在解析…", level: .info)
                    await self.parseShareInput()
                }
            }
        }
    }
}
