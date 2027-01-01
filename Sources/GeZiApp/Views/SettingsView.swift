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

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import GeZiCore
import GeZiDownloadEngine

public struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var scheme

    @State private var showOverloadConfirm = false
    @State private var showDiskOverridePopover = false

    private static let speedLimitPresets: [(label: String, kb: Int)] = [
        ("不限速", 0),
        ("1 MB/s", 1024),
        ("2 MB/s", 2048),
        ("5 MB/s", 5120),
        ("10 MB/s", 10240),
        ("20 MB/s", 20480),
        ("50 MB/s", 51200),
    ]

    private static let memoryBufferPresets: [(label: String, mb: Int)] = [
        ("自动", 0),
        ("64 MB", 64),
        ("128 MB", 128),
        ("256 MB", 256),
        ("512 MB", 512),
    ]

    public init() {}

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        ScrollView {
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 16) {
                    networkCard(p: p)
                    storageCard(p: p)
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 16) {
                    windowCard(p: p)
                    appearanceCard(p: p)
                    playerAndDiagnosticsCard(p: p)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(18)
        }
        .background(p.appBg)
        .alert("确认切换到「超载」档位（单文件最高 2048 路）？", isPresented: $showOverloadConfirm) {
            Button("确认开启超载", role: .destructive) {
                appState.settings.speedTier = .overload
                appState.showIslandNotice("已切换到超载档位（上限 2048 路）", level: .warning)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("超高并发可能增加网盘风控限流概率，机械硬盘上调高并发反而会因寻道变慢。")
        }
    }

    // MARK: - Network & Concurrency Card

    private func networkCard(p: GeZiPalette) -> some View {
        let tierBinding = Binding<SpeedTier>(
            get: { appState.settings.speedTier },
            set: { appState.settings.speedTier = $0 }
        )

        return GeZiCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("网络与并发下载", icon: "speedometer", p: p)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("速度档位（单文件并发上限）")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(p.textPrimary)
                        Spacer()
                        SpeedTierSlider(tier: tierBinding) { picked in
                            if picked == .overload && appState.settings.speedTier != .overload {
                                showOverloadConfirm = true
                            } else {
                                let lowered = picked.ceiling < appState.settings.speedTier.ceiling
                                appState.settings.speedTier = picked
                                if lowered {
                                    appState.showIslandNotice("已降档至「\(picked.name)」（超上限网盘已自动收口到 \(picked.ceiling) 路）", level: .info)
                                }
                            }
                        }
                        Button {
                            showDiskOverridePopover.toggle()
                        } label: {
                            Image(systemName: "internaldrive")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(GeZiSecondaryButtonStyle())
                        .help("手动指定磁盘类型（当前：\(appState.effectiveDiskMedia.rawValue)）")
                        .popover(isPresented: $showDiskOverridePopover) {
                            diskOverridePopover(p: p)
                        }
                    }
                    Text(appState.settings.speedTier.hint)
                        .font(.system(size: 11.5))
                        .foregroundColor(p.textTertiary)
                }

                Divider()

                // Per-pan concurrency & HTTP protocol selector (自动 / H1 / H2)
                VStack(spacing: 10) {
                    ForEach(PanKind.allCases) { kind in
                        let presets = appState.settings.speedTier.visiblePresets(from: kind.threadPresets)
                        let threadBinding = Binding<Int>(
                            get: { appState.settings.threads(for: kind) },
                            set: { appState.settings.setThreads($0, for: kind) }
                        )
                        let options = presets.contains(threadBinding.wrappedValue)
                            ? presets
                            : (presets + [threadBinding.wrappedValue]).sorted()

                        let protoBinding = Binding<PanProtocolMode>(
                            get: { appState.settings.protocolMode(for: kind) },
                            set: { appState.settings.setProtocolMode($0, for: kind) }
                        )

                        HStack(spacing: 8) {
                            Text(kind.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(p.textPrimary)
                            Spacer()
                            Picker("", selection: threadBinding) {
                                ForEach(options, id: \.self) { n in
                                    Text(n == kind.defaultConcurrency ? "\(n) 路 (默认)" : "\(n) 路").tag(n)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 116)

                            Picker("", selection: protoBinding) {
                                ForEach(PanProtocolMode.allCases) { mode in
                                    Text(mode.name).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 120)
                        }
                    }
                }

                Divider()

                HStack {
                    Text("同时下载文件数")
                        .font(.system(size: 12.5))
                        .foregroundColor(p.textPrimary)
                    Spacer()
                    Stepper(value: $appState.settings.concurrentTasks, in: 1...8) {
                        Text("\(appState.settings.concurrentTasks) 个")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全局限速")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("立即保存生效，并写入脱敏诊断报告便于核对")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Picker("", selection: $appState.settings.maxTotalSpeedKBps) {
                        ForEach(Self.speedLimitPresets, id: \.kb) { opt in
                            Text(opt.label).tag(opt.kb)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 116)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("机械硬盘（HDD）物理盘并发封顶")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("当前磁盘：\(appState.effectiveDiskMedia.rawValue)（\(appState.settings.diskMediaOverride.displayName)）")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Picker("", selection: $appState.settings.hddMaxConcurrency) {
                        ForEach([16, 32, 64, 128], id: \.self) { n in
                            Text(n == 32 ? "32 路 (默认)" : "\(n) 路").tag(n)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 116)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("跟随系统代理")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("默认直连以启用 H2/H1 独立多连接；开启后按系统代理路由")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.useSystemProxy)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }
        }
    }

    private func diskOverridePopover(p: GeZiPalette) -> some View {
        let overrideBinding = Binding<DiskMediaOverride>(
            get: { appState.settings.diskMediaOverride },
            set: { appState.settings.diskMediaOverride = $0 }
        )
        return VStack(alignment: .leading, spacing: 10) {
            Text("手动指定目标磁盘类型")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(p.textPrimary)
            Text("机械硬盘将自动按物理盘限制并发（默认 32 路）并禁用边下边看。")
                .font(.system(size: 11))
                .foregroundColor(p.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("", selection: overrideBinding) {
                ForEach(DiskMediaOverride.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
        .padding(14)
        .frame(width: 260)
        .background(p.appBg)
    }

    // MARK: - Storage & Verification Card

    private func storageCard(p: GeZiPalette) -> some View {
        GeZiCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("存储与完整性校验", icon: "externaldrive", p: p)

                VStack(alignment: .leading, spacing: 6) {
                    Text("默认下载目录")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(p.textPrimary)
                    HStack(spacing: 8) {
                        Text(appState.settings.downloadDir.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(p.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(p.surfaceSunken)
                            .clipShape(RoundedRectangle(cornerRadius: 7))

                        Button {
                            chooseDownloadDirectory()
                        } label: {
                            Label("更改…", systemImage: "pencil")
                        }
                        .buttonStyle(GeZiSecondaryButtonStyle())

                        Button {
                            PlayerLocator.openDirectory(appState.settings.downloadDir)
                        } label: {
                            Label("打开", systemImage: "folder")
                        }
                        .buttonStyle(GeZiSecondaryButtonStyle())
                    }
                    Text("更改目录后新任务会启用新目录")
                        .font(.system(size: 11))
                        .foregroundColor(p.textTertiary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("内存写盘缓存上限")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Spacer()
                        Picker("", selection: $appState.settings.memoryBufferMB) {
                            ForEach(Self.memoryBufferPresets, id: \.mb) { opt in
                                Text(opt.label).tag(opt.mb)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 270)
                    }
                    Text("自动模式按活跃任务动态均分（单任务 16–64 MB）；内存充裕时可手动调大减少写盘次数")
                        .font(.system(size: 11))
                        .foregroundColor(p.textTertiary)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("下载完成后自动清理网盘临时转存副本")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("释放网盘空间，不影响已下载到本地的文件")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.autoCleanTransfer)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("严格哈希校验（SHA-256 / SHA-1 / MD5）")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("关闭时使用毫秒级结构与字节数校验；开启后逐字节校验网盘返回的真实哈希")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.strictVerify)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("清理残留分片与临时元数据")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("仅清理 24 小时前的 GeZi 临时分片，绝不误删 .part01.rar 等分卷包")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Button("立即扫描清理") {
                        let res = PartsSweeper.sweep(directories: [appState.settings.downloadDir])
                        if res.anythingDone {
                            appState.showIslandNotice("已清理 \(res.removed) 个残留文件，释放 \(FormatUtil.size(res.freedBytes))", level: .success)
                        } else {
                            appState.showIslandNotice("下载目录很干净，未发现过期残留分片", level: .info)
                        }
                    }
                    .buttonStyle(GeZiSecondaryButtonStyle())
                }
            }
        }
    }

    // MARK: - Window & Background Behavior Card

    private func windowCard(p: GeZiPalette) -> some View {
        GeZiCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("窗口与后台行为", icon: "macwindow", p: p)

                HStack {
                    Text("点击主窗口关闭按钮时")
                        .font(.system(size: 12.5))
                        .foregroundColor(p.textPrimary)
                    Spacer()
                    Picker("", selection: $appState.settings.closeBehavior) {
                        ForEach(CloseBehavior.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动监听剪贴板分享链接")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("复制夸克 / UC / 阿里 / 迅雷分享链接时自动填入并解析")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.clipboardMonitor)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("下载期间防止 Mac 自动休眠")
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                        Text("使用 macOS IOKit 电源断言，所有任务结束后自动恢复正常休眠")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.settings.preventSleepWhileDownloading)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }
        }
    }

    // MARK: - Appearance Card

    private func appearanceCard(p: GeZiPalette) -> some View {
        GeZiCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("外观主题", icon: "paintbrush", p: p)

                HStack(spacing: 8) {
                    ForEach(ThemeMode.allCases) { mode in
                        let selected = (appState.settings.themeMode == mode)
                        Button {
                            appState.settings.themeMode = mode
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: themeIcon(mode))
                                Text(mode.displayName)
                                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            }
                            .foregroundColor(selected ? p.primary : p.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(selected ? p.primaryLight : p.surfaceSunken)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(selected ? p.primary : p.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 8) {
                    Text("当前调色板")
                        .font(.system(size: 11.5))
                        .foregroundColor(p.textTertiary)
                    Spacer()
                    ForEach([p.primary, p.success, p.warning, p.danger], id: \.self) { color in
                        Circle().fill(color).frame(width: 12, height: 12)
                    }
                }
            }
        }
    }

    // MARK: - Player (with HDD Frosted Overlay) & Diagnostics Card

    private func playerAndDiagnosticsCard(p: GeZiPalette) -> some View {
        let detected = PlayerLocator.detect(customPath: appState.settings.customPlayerPath)
        let isHdd = (appState.effectiveDiskMedia == .hdd)

        return GeZiCard {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("边下边播与脱敏诊断", icon: "play.tv", p: p)

                ZStack {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("视频播放器")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(p.textPrimary)
                            if let detected {
                                Text("已检测到 \(detected.name)（\(detected.appPath)）")
                                    .font(.system(size: 11))
                                    .foregroundColor(p.success)
                            } else {
                                Text("未检测到 IINA / VLC，将使用系统默认应用打开")
                                    .font(.system(size: 11))
                                    .foregroundColor(p.textTertiary)
                            }
                        }
                        Spacer()
                        if !appState.settings.customPlayerPath.isEmpty {
                            Button("重置") { appState.settings.customPlayerPath = "" }
                                .buttonStyle(GeZiSecondaryButtonStyle())
                        }
                        Button("指定 .app…") { chooseCustomPlayer() }
                            .buttonStyle(GeZiSecondaryButtonStyle())
                    }
                    .padding(.vertical, 6)
                    .opacity(isHdd ? 0.35 : 1.0)
                    .disabled(isHdd)

                    if isHdd {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundColor(p.warning)
                            Text("机械硬盘无法支持边下边看（随机读写寻道会导致卡顿）")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(p.textPrimary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.warning.opacity(0.45), lineWidth: 1))
                    }
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("运行日志详细程度")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(p.textPrimary)
                        Text("详细视图包含 [h1]/[h2] 协议识别、连接池摘要与分片重试信息")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Picker("", selection: $appState.settings.logVerbose) {
                        Text("简单").tag(false)
                        Text("详细").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 116)
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导出脱敏诊断报告")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(p.textPrimary)
                        Text("自动隐藏所有 Cookie、Token 与用户目录，含限速与协议策略快照")
                            .font(.system(size: 11))
                            .foregroundColor(p.textTertiary)
                    }
                    Spacer()
                    Button("导出 .txt") { exportDiagnostics() }
                        .buttonStyle(GeZiSecondaryButtonStyle())
                }
            }
        }
    }

    // MARK: - Helpers

    private func sectionTitle(_ title: String, icon: String, p: GeZiPalette) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(p.primary)
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(p.textPrimary)
        }
    }

    private func themeIcon(_ mode: ThemeMode) -> String {
        switch mode {
        case .light: return "sun.max"
        case .dark: return "moon"
        case .system: return "laptopcomputer"
        }
    }

    private func chooseDownloadDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择下载目录"
        panel.directoryURL = URL(fileURLWithPath: appState.settings.downloadDir)
        if panel.runModal() == .OK, let url = panel.url {
            appState.settings.downloadDir = url.path
            appState.showIslandNotice("下载目录已更新（新任务生效）", level: .success)
        }
    }

    private func chooseCustomPlayer() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "选择播放器"
        if panel.runModal() == .OK, let url = panel.url {
            appState.settings.customPlayerPath = url.path
            appState.showIslandNotice("已指定播放器：\(url.lastPathComponent)", level: .success)
        }
    }

    private func exportDiagnostics() {
        let report = DiagnosticsPack.buildReport(
            appVersion: GitHubReleaseChecker.currentVersion.description,
            speedTier: appState.settings.speedTier,
            panThreads: [
                .quark: appState.settings.threads(for: .quark),
                .uc: appState.settings.threads(for: .uc),
                .aliyun: appState.settings.threads(for: .aliyun),
                .xunlei: appState.settings.threads(for: .xunlei),
            ],
            concurrentTasks: appState.settings.concurrentTasks,
            downloadDir: appState.settings.downloadDir,
            recentLogs: appState.logs.map(\.message),
            maxTotalSpeedKBps: appState.settings.maxTotalSpeedKBps,
            memoryBufferMB: appState.settings.memoryBufferMB,
            diskMediaLabel: "\(appState.effectiveDiskMedia.rawValue) (\(appState.settings.diskMediaOverride.displayName))",
            panProtocols: appState.settings.allProtocolModes
        )
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "gezi-macos-diagnostics.txt"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try report.write(to: url, atomically: true, encoding: .utf8)
                appState.showIslandNotice("脱敏诊断报告已导出", level: .success)
            } catch {
                appState.showIslandNotice("导出失败：\(error.localizedDescription)", level: .error)
            }
        }
    }
}
