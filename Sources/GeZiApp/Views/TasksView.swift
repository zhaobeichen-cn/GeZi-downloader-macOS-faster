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
import GeZiCore

public struct TasksView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var scheme

    public init() {}

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        VStack(spacing: 12) {
            toolbar(p: p)
            taskListCard(p: p)
            bottomStatusBar(p: p)
            if appState.showLogDrawer {
                logDrawer(p: p)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.appBg)
    }

    // MARK: - Top Toolbar & Filter Pills

    private func toolbar(p: GeZiPalette) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(TaskFilter.allCases) { f in
                        let active = (appState.taskFilter == f)
                        Button {
                            appState.taskFilter = f
                        } label: {
                            Text(f.rawValue)
                                .font(.system(size: 12, weight: active ? .semibold : .medium))
                                .foregroundColor(active ? p.textPrimary : p.textSecondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(active ? p.surface : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(p.surfaceSunken)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(p.border, lineWidth: 1))

                Spacer()

                Button {
                    appState.togglePauseResumeAll()
                } label: {
                    let hasRunning = (appState.activeDownloadCount + appState.waitingLinkCount) > 0
                    Label(
                        hasRunning ? "暂停全部" : "恢复全部",
                        systemImage: hasRunning ? "pause.fill" : "play.fill"
                    )
                }
                .buttonStyle(GeZiSecondaryButtonStyle())
                .disabled(appState.tasks.isEmpty)

                Button("清空已完成") {
                    appState.clearCompletedTasks()
                }
                .buttonStyle(GeZiSecondaryButtonStyle())
            }

            HStack(spacing: 8) {
                Button {
                    appState.showPendingSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("未完成 \(appState.pendingRecords.count)")
                        if !appState.pendingRecords.isEmpty {
                            Circle().fill(p.danger).frame(width: 6.5, height: 6.5)
                        }
                    }
                }
                .buttonStyle(GeZiSecondaryButtonStyle())

                Button {
                    appState.showCompletedSheet = true
                } label: {
                    Label("下载历史 (\(appState.completedRecords.count))", systemImage: "checkmark.circle")
                }
                .buttonStyle(GeZiSecondaryButtonStyle())

                Button {
                    PlayerLocator.openDirectory(appState.settings.downloadDir)
                } label: {
                    Label("打开下载目录", systemImage: "folder")
                }
                .buttonStyle(GeZiSecondaryButtonStyle())

                Spacer()

                Button {
                    appState.miniWindow.toggle(appState: appState) {
                        NSApp.activate(ignoringOtherApps: true)
                        NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
                    }
                } label: {
                    Label("悬浮小窗", systemImage: "macwindow.on.rectangle")
                }
                .buttonStyle(GeZiSecondaryButtonStyle())

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        appState.showLogDrawer.toggle()
                    }
                } label: {
                    Label("运行日志", systemImage: "terminal")
                }
                .buttonStyle(GeZiSecondaryButtonStyle())
            }
        }
    }

    // MARK: - Grouped Task List (PanKind -> TaskGroup)

    private struct PanSection: Identifiable {
        let pan: PanKind
        let groups: [GroupBucket]
        var id: Int { pan.rawValue }
    }

    private struct GroupBucket: Identifiable {
        let id: String
        let title: String
        let items: [DownloadTaskItem]
    }

    private var groupedSections: [PanSection] {
        let list = appState.filteredTasks
        guard !list.isEmpty else { return [] }
        var sections: [PanSection] = []
        for pan in PanKind.allCases {
            let panItems = list.filter { $0.panKind == pan }
            guard !panItems.isEmpty else { continue }
            var order: [String] = []
            var map: [String: [DownloadTaskItem]] = [:]
            var titles: [String: String] = [:]
            for it in panItems {
                let gid = it.taskGroupId.isEmpty ? "single-\(it.id.uuidString)" : it.taskGroupId
                if map[gid] == nil {
                    order.append(gid)
                    titles[gid] = it.taskGroupName
                }
                map[gid, default: []].append(it)
            }
            let buckets = order.compactMap { gid -> GroupBucket? in
                guard let items = map[gid] else { return nil }
                return GroupBucket(id: gid, title: titles[gid] ?? "", items: items)
            }
            sections.append(PanSection(pan: pan, groups: buckets))
        }
        return sections
    }

    private func taskListCard(p: GeZiPalette) -> some View {
        GeZiCard(padding: 0) {
            if appState.filteredTasks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 32))
                        .foregroundColor(p.textTertiary)
                    Text("暂无符合条件的下载任务")
                        .font(.system(size: 13))
                        .foregroundColor(p.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(groupedSections) { section in
                            // Pan header
                            HStack(spacing: 8) {
                                PanBadgeView(kind: section.pan)
                                Text(section.pan.displayName)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(p.textSecondary)
                                let count = section.groups.reduce(0) { $0 + $1.items.count }
                                Text("共 \(count) 项")
                                    .font(.system(size: 11))
                                    .foregroundColor(p.textTertiary)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(p.surfaceAlt)

                            Divider()

                            ForEach(section.groups) { bucket in
                                if bucket.items.count > 1 && !bucket.title.isEmpty {
                                    HStack(spacing: 6) {
                                        Image(systemName: "folder.badge.arrow.down")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(p.textTertiary)
                                        Text("\(bucket.title) · \(bucket.items.count) 个文件")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundColor(p.textTertiary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 4)
                                    .background(p.surfaceSunken.opacity(0.6))
                                }

                                ForEach(bucket.items) { task in
                                    TaskRowView(item: task)
                                    Divider().padding(.leading, 16)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Full-Width Bottom Status Bar (v2.5.1)

    private func bottomStatusBar(p: GeZiPalette) -> some View {
        let active = appState.activeDownloadCount
        let waiting = appState.waitingLinkCount
        let speed = appState.totalSmoothedSpeedBps
        let agg = appState.aggregateActiveBytes
        let pct = agg.total > 0 ? min(1.0, max(0.0, Double(agg.done) / Double(agg.total))) : 0

        let dotColor: Color = active > 0 ? p.success : (waiting > 0 ? p.warning : p.textTertiary.opacity(0.6))
        let statusLabel: String = {
            if active > 0 && waiting > 0 {
                return "正在下载 \(active) 项 · \(waiting) 项等待取链"
            } else if active > 0 {
                return "正在下载 \(active) 项"
            } else if waiting > 0 {
                return "\(waiting) 项等待取链"
            } else {
                return "空闲"
            }
        }()

        return GeZiCard(padding: 10) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Circle().fill(dotColor).frame(width: 7.5, height: 7.5)
                    Text(statusLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(p.textPrimary)
                        .lineLimit(1)
                }

                Divider().frame(height: 16)

                Text(FormatUtil.speed(speed))
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(speed > 0 ? p.success : p.textTertiary)
                    .monospacedDigit()
                    .frame(minWidth: 86, alignment: .leading)

                if !appState.speedHistorySamples.isEmpty {
                    SpeedSparklineView(samples: appState.speedHistorySamples)
                }

                Spacer(minLength: 8)

                if agg.total > 0 {
                    HStack(spacing: 8) {
                        Text("\(FormatUtil.size(agg.done)) / \(FormatUtil.size(agg.total))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(p.textSecondary)
                            .monospacedDigit()

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(p.surfaceSunken).frame(height: 6)
                                Capsule()
                                    .fill(active > 0 ? p.primary : p.borderStrong)
                                    .frame(width: max(0, geo.size.width * pct), height: 6)
                            }
                        }
                        .frame(width: 96, height: 6)

                        Text(FormatUtil.percent(agg.done, agg.total))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(p.primary)
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
    }

    // MARK: - Collapsible Log Drawer (Simple / Detailed Toggle)

    private func logDrawer(p: GeZiPalette) -> some View {
        let displayed = appState.visibleLogs
        return GeZiCard(padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Label("脱敏运行日志（\(displayed.count)/\(appState.logs.count)）", systemImage: "terminal")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(p.textPrimary)

                    Picker("", selection: $appState.settings.logVerbose) {
                        Text("简单").tag(false)
                        Text("详细").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 112)

                    Spacer()

                    Button("复制") {
                        let text = displayed.map { formatLogLine($0) }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        appState.showIslandNotice("已复制运行日志", level: .info)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundColor(p.primary)

                    Button("清空") {
                        appState.logs.removeAll()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundColor(p.textSecondary)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(displayed.suffix(200).reversed()) { entry in
                            Text(formatLogLine(entry))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(entry.isDetail ? p.textTertiary : p.textSecondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: 132)
                .padding(8)
                .background(p.surfaceSunken)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func formatLogLine(_ entry: LogEntry) -> String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let ts = df.string(from: entry.timestamp)
        let suffix = entry.repeatCount > 1 ? " (×\(entry.repeatCount))" : ""
        return "[\(ts)] \(entry.message)\(suffix)"
    }
}

private struct TaskRowView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var item: DownloadTaskItem

    var body: some View {
        let p = GeZiPalette.for(scheme)
        let isHdd = (appState.effectiveDiskMedia == .hdd)
        let canPlay = item.isPlayableMedia && !item.isPlaceholder && !isHdd && (item.state == .downloading || item.state == .paused || item.state == .completed)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FileTypeIconView(name: item.fileName, isDir: false)

                if item.isTransferFree {
                    Text("免转存")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(p.success)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(p.success.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                if !item.protocolLabel.isEmpty && item.state == .downloading {
                    Text(item.protocolLabel)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(p.textSecondary)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(p.surfaceSunken)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                Text(item.fileName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                statusPill(p: p)
                actionButtons(p: p, canPlay: canPlay)
            }

            if !item.isPlaceholder {
                LaneStripView(lanes: item.laneProgress, isCompleted: item.state == .completed)
            }

            HStack(spacing: 12) {
                Text("\(FormatUtil.size(item.downloadedBytes)) / \(item.totalBytes > 0 ? FormatUtil.size(item.totalBytes) : "未知")")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(p.textSecondary)

                Text(FormatUtil.percent(item.downloadedBytes, item.totalBytes))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(item.state == .completed ? p.success : p.primary)

                if item.state == .downloading {
                    let shownSpeed = item.displaySpeedBps > 0 ? item.displaySpeedBps : item.speedBps
                    Text(FormatUtil.speed(shownSpeed))
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(shownSpeed > 0 ? p.success : p.textTertiary)

                    if item.activeConnections > 0 {
                        Text("\(item.activeConnections)/\(item.targetConnections) 路")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(p.textTertiary)
                    }

                    if shownSpeed > 0 && item.totalBytes > item.downloadedBytes {
                        let etaSec = Double(item.totalBytes - item.downloadedBytes) / shownSpeed
                        Text("剩余 \(FormatUtil.eta(seconds: etaSec))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(p.textTertiary)
                    }
                } else if item.state == .completed && item.peakSpeedBps > 0 {
                    Text("峰值 \(FormatUtil.speed(Double(item.peakSpeedBps)))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(p.textTertiary)
                }

                Spacer()

                if !item.statusDetail.isEmpty {
                    Text(item.statusDetail)
                        .font(.system(size: 11))
                        .foregroundColor(item.state == .failed ? p.danger : p.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contextMenu {
            if [.waitingLink, .downloading, .queued, .preparing].contains(item.state) {
                Button("暂停") { appState.pauseTask(item) }
            }
            if item.state == .paused || item.state == .failed {
                Button("继续 / 重试") { appState.resumeTask(item) }
            }
            if canPlay {
                Button("边下边播（VLC / IINA）") {
                    let res = PlayerLocator.playFile(at: item.destinationPath, customPlayerPath: appState.settings.customPlayerPath)
                    appState.showIslandNotice(res.info, level: res.ok ? .success : .warning)
                }
            }
            if !item.isPlaceholder {
                Button("在 Finder 中显示") {
                    PlayerLocator.revealInFinder(item.destinationPath)
                }
            }
            Divider()
            Button("取消并删除本地分片", role: .destructive) {
                appState.cancelTask(item)
            }
        }
    }

    private func statusPill(p: GeZiPalette) -> some View {
        let fg: Color
        let bg: Color
        switch item.state {
        case .completed:
            fg = p.success; bg = p.success.opacity(0.14)
        case .failed:
            fg = p.danger; bg = p.dangerLight
        case .paused:
            fg = p.warning; bg = p.warningLight
        case .waitingLink:
            fg = p.warning; bg = p.warningLight
        case .downloading:
            fg = p.primary; bg = p.primaryLight
        default:
            fg = p.textSecondary; bg = p.surfaceSunken
        }
        return Text(item.displayStatusText)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(bg)
            .clipShape(Capsule())
    }

    private func actionButtons(p: GeZiPalette, canPlay: Bool) -> some View {
        HStack(spacing: 4) {
            if canPlay {
                iconButton("play.rectangle", help: "边下边播（VLC / IINA）", color: p.primary) {
                    let res = PlayerLocator.playFile(at: item.destinationPath, customPlayerPath: appState.settings.customPlayerPath)
                    appState.showIslandNotice(res.info, level: res.ok ? .success : .warning)
                }
            }

            if [.waitingLink, .downloading, .queued, .preparing].contains(item.state) {
                iconButton("pause.circle", help: "暂停", color: p.textSecondary) {
                    appState.pauseTask(item)
                }
            } else if item.state == .paused || item.state == .failed {
                iconButton("play.circle", help: "继续 / 重试", color: p.primary) {
                    appState.resumeTask(item)
                }
            }

            if !item.isPlaceholder {
                iconButton("folder", help: "在 Finder 中显示", color: p.textSecondary) {
                    PlayerLocator.revealInFinder(item.destinationPath)
                }
            }

            if item.state == .completed {
                iconButton("xmark", help: "从列表移除", color: p.textTertiary) {
                    appState.removeTaskRow(item)
                }
            } else {
                iconButton("trash", help: "取消并清理残留", color: p.danger) {
                    appState.cancelTask(item)
                }
            }
        }
    }

    private func iconButton(_ systemName: String, help: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundColor(color)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
