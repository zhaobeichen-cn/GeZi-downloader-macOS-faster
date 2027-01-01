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

public struct AboutView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.colorScheme) private var scheme

    @State private var legalModalPayload: LegalDocPayload? = nil
    @State private var isCheckingUpdate = false

    public init() {}

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        ScrollView {
            VStack(spacing: 16) {
                heroCard(p: p)
                metricsStrip(p: p)
                featuresGrid(p: p)
                legalComplianceCard(p: p)
            }
            .padding(18)
        }
        .background(p.appBg)
        .sheet(item: $legalModalPayload) { payload in
            LegalTextSheet(title: payload.title, content: payload.content)
        }
    }

    // MARK: - Brand Hero Card

    private func heroCard(p: GeZiPalette) -> some View {
        GeZiCard(padding: 20) {
            HStack(spacing: 16) {
                if let img = GeZiLogoLoader.loadImage() {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    Image(systemName: "paperplane.circle.fill")
                        .font(.system(size: 54))
                        .foregroundColor(p.primary)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("鸽子下载 for macOS")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(p.textPrimary)
                        Text("v\(GitHubReleaseChecker.currentVersion.description)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(p.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(p.primaryLight)
                            .clipShape(Capsule())
                    }
                    Text("夸克 · UC · 阿里云盘 · 迅雷云盘 原生多连接高速下载器")
                        .font(.system(size: 13))
                        .foregroundColor(p.textSecondary)
                    Text("100% Swift 原生构建，无第三方二进制依赖，基于 AGPL-3.0 协议开源。")
                        .font(.system(size: 11.5))
                        .foregroundColor(p.textTertiary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 8) {
                    Button {
                        isCheckingUpdate = true
                        Task {
                            await appState.checkForUpdates(manual: true)
                            isCheckingUpdate = false
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if isCheckingUpdate {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text("检查更新")
                            if appState.hasUnseenUpdate {
                                Circle().fill(p.danger).frame(width: 6.5, height: 6.5)
                            }
                        }
                    }
                    .buttonStyle(GeZiSolidButtonStyle())
                    .disabled(isCheckingUpdate)

                    Button("GitHub 仓库") {
                        if let url = URL(string: GitHubReleaseChecker.repoUrl) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(GeZiSecondaryButtonStyle())

                    if !appState.updateCheckInlineStatus.isEmpty {
                        Text(appState.updateCheckInlineStatus)
                            .font(.system(size: 11))
                            .foregroundColor(p.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    // MARK: - 4-Metric Strip

    private func metricsStrip(p: GeZiPalette) -> some View {
        HStack(spacing: 12) {
            metricTile(value: "4 家网盘", label: "夸克 / UC / 阿里 / 迅雷", p: p)
            metricTile(value: "2048 路", label: "H2 / H1 自适应并发上限", p: p)
            metricTile(value: "0 外部包", label: "100% Apple 原生框架", p: p)
            metricTile(value: "AGPL-3.0", label: "自由开源 · 源码同步", p: p)
        }
    }

    private func metricTile(value: String, label: String, p: GeZiPalette) -> some View {
        GeZiCard(padding: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(value)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(p.textPrimary)
                Text(label)
                    .font(.system(size: 11))
                    .foregroundColor(p.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Feature Highlights

    private func featuresGrid(p: GeZiPalette) -> some View {
        HStack(alignment: .top, spacing: 14) {
            GeZiCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("macOS 原生引擎特性")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(p.textPrimary)
                    featureBullet("按 host 识别 H2 / H1 协议自适应，结合多连接池与 AIMD 限速自调", p: p)
                    featureBullet("共享文件 pwrite + 可配置合并写缓存 + 1 秒诚实刷盘加密续传", p: p)
                    featureBullet("卡 99% 收尾保护、0 B/s 自动换链、3 分钟 × 2 轮断连自动重试", p: p)
                    featureBullet("MP4 尾部 moov 优先预取与缓冲救援，支持 IINA / VLC 边下边播", p: p)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GeZiCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("安全与生态集成")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(p.textPrimary)
                    featureBullet("macOS Keychain + CryptoKit AES-256-GCM 凭证加密存储", p: p)
                    featureBullet("每网盘独立 WKWebsiteDataStore 会话隔离，原生 Vision 扫二维码", p: p)
                    featureBullet("纯 Swift secp256k1 签名（阿里云盘）与 10 轮风控签名（迅雷）", p: p)
                    featureBullet("支持菜单栏常驻、悬浮小窗、IOKit 防休眠与一键导出脱敏诊断", p: p)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func featureBullet(_ text: String, p: GeZiPalette) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundColor(p.success)
                .padding(.top, 2)
            Text(text)
                .font(.system(size: 12))
                .foregroundColor(p.textSecondary)
        }
    }

    // MARK: - AGPL-3.0 Appropriate Legal Notices Card

    private func legalComplianceCard(p: GeZiPalette) -> some View {
        GeZiCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "doc.badge.gearshape")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(p.primary)
                    Text("开源许可证与版权声明（AGPL-3.0 Appropriate Legal Notices）")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(p.textPrimary)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Copyright (C) 2026 Yi Yuan — 原版 GeZi-downloader (Windows)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(p.textPrimary)
                    Text("Copyright (C) 2026 sumomoshinqi — GeZi-downloader-macOS v2.4.4 原生移植")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(p.textPrimary)
                    Text("Copyright (C) 2026 zhaobeichen-cn — GeZi-downloader-macOS-faster (v2.5.1 引擎与体验升级)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(p.textPrimary)
                    Text("本程序为自由软件：您可以在 GNU Affero General Public License v3.0 或更高版本（AGPL-3.0-or-later）条款下重新分发和/或修改本程序。本程序按「原样」提供，不附带任何明示或默示担保（NO WARRANTY）。")
                        .font(.system(size: 11.5))
                        .foregroundColor(p.textSecondary)
                        .padding(.top, 2)
                    Text("本工具仅用于个人合法保存与下载自有或已获授权的网盘文件，请遵守各网盘服务条款及当地法律法规。")
                        .font(.system(size: 11.5))
                        .foregroundColor(p.textTertiary)
                }

                Divider()

                HStack(spacing: 10) {
                    Button("查看完整 LICENSE (AGPL-3.0)") {
                        legalModalPayload = LegalDocPayload(
                            title: "GNU Affero General Public License v3.0",
                            content: loadBundledText(named: "LICENSE", ext: "txt")
                                ?? "请访问 https://www.gnu.org/licenses/agpl-3.0 查看完整许可证文本。"
                        )
                    }
                    .buttonStyle(GeZiSecondaryButtonStyle())

                    Button("查看 THIRD-PARTY-NOTICES") {
                        legalModalPayload = LegalDocPayload(
                            title: "第三方组件与上游致谢声明（THIRD-PARTY-NOTICES）",
                            content: loadBundledText(named: "THIRD-PARTY-NOTICES", ext: "txt")
                                ?? "请访问仓库根目录查看 THIRD-PARTY-NOTICES.md。"
                        )
                    }
                    .buttonStyle(GeZiSecondaryButtonStyle())

                    Spacer()

                    Button("上游 Windows 原版仓库") {
                        if let url = URL(string: GitHubReleaseChecker.upstreamRepoUrl) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(p.primary)
                }
            }
        }
    }

    private func loadBundledText(named name: String, ext: String) -> String? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext),
           let str = try? String(contentsOf: url, encoding: .utf8) {
            return str
        }
        if let resDir = Bundle.main.resourceURL?.appendingPathComponent("GeZi_GeZiApp.bundle"),
           let b = Bundle(url: resDir),
           let url = b.url(forResource: name, withExtension: ext),
           let str = try? String(contentsOf: url, encoding: .utf8) {
            return str
        }
        if !Bundle.main.bundlePath.hasSuffix(".app"),
           let url = Bundle.module.url(forResource: name, withExtension: ext),
           let str = try? String(contentsOf: url, encoding: .utf8) {
            return str
        }
        return nil
    }
}

private struct LegalDocPayload: Identifiable {
    let id = UUID()
    let title: String
    let content: String
}
