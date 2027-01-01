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
import GeZiCore

/// Multi-segment lane strip visualization showing chunk completion across the entire file.
public struct LaneStripView: View {
    @Environment(\.colorScheme) private var scheme
    public let lanes: [Double]
    public let isCompleted: Bool

    public init(lanes: [Double], isCompleted: Bool) {
        self.lanes = lanes
        self.isCompleted = isCompleted
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        let bars = lanes.isEmpty ? Array(repeating: isCompleted ? 1.0 : 0.0, count: 24) : lanes
        HStack(spacing: 2) {
            ForEach(Array(bars.enumerated()), id: \.offset) { _, ratio in
                let clamped = min(1.0, max(0.0, ratio))
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(
                        clamped >= 0.99
                            ? (isCompleted ? p.success : p.primary)
                            : (clamped > 0.02 ? p.primary.opacity(0.35 + clamped * 0.55) : p.surfaceSunken)
                    )
                    .frame(height: 6)
            }
        }
    }
}

/// Three-stop Speed Tier segmented slider (Standard 512 / Output 1024 / Overdrive 2048).
public struct SpeedTierSlider: View {
    @Environment(\.colorScheme) private var scheme
    @Binding public var tier: SpeedTier
    public var onSelect: ((SpeedTier) -> Void)?

    public init(tier: Binding<SpeedTier>, onSelect: ((SpeedTier) -> Void)? = nil) {
        self._tier = tier
        self.onSelect = onSelect
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        HStack(spacing: 3) {
            ForEach(SpeedTier.allCases) { item in
                let selected = (tier == item)
                Button {
                    if let onSelect {
                        onSelect(item)
                    } else {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.8)) {
                            tier = item
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(dotColor(for: item, palette: p))
                            .frame(width: 6, height: 6)
                        Text(item.name)
                            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    }
                    .foregroundColor(selected ? p.textPrimary : p.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(selected ? selectedBg(for: item, palette: p) : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .shadow(color: selected ? Color.black.opacity(0.08) : .clear, radius: 2, y: 1)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(p.surfaceSunken)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(p.border, lineWidth: 1))
    }

    private func dotColor(for item: SpeedTier, palette p: GeZiPalette) -> Color {
        switch item {
        case .standard: return p.textSecondary
        case .boost: return p.warning
        case .overload: return p.danger
        }
    }

    private func selectedBg(for item: SpeedTier, palette p: GeZiPalette) -> Color {
        switch item {
        case .standard: return p.surface
        case .boost: return p.warning.opacity(scheme == .dark ? 0.22 : 0.14)
        case .overload: return p.danger.opacity(scheme == .dark ? 0.24 : 0.14)
        }
    }
}

/// Upgraded Dynamic Island pill with flat glow status dot, hover pause, and optional action button (v2.5.1).
public struct DynamicIslandView: View {
    @Environment(\.colorScheme) private var scheme
    public let island: IslandState
    public let onHoverChanged: (Bool) -> Void
    public let onRevealUpdate: (String) -> Void
    public let onDismiss: () -> Void

    public init(
        island: IslandState,
        onHoverChanged: @escaping (Bool) -> Void,
        onRevealUpdate: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.island = island
        self.onHoverChanged = onHoverChanged
        self.onRevealUpdate = onRevealUpdate
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        HStack(spacing: 9) {
            Circle()
                .fill(dotColor(p))
                .frame(width: 7.5, height: 7.5)
                .shadow(color: dotColor(p).opacity(0.6), radius: 4)

            switch island.mode {
            case .notice(let text, _):
                Text(text)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(2)

            case .queued(let files, let totalBytes):
                let sizeStr = totalBytes > 0 ? " · \(FormatUtil.size(totalBytes))" : ""
                Text("已加入下载队列：\(files) 个文件\(sizeStr)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(1)

            case .stage(let text):
                ProgressView().controlSize(.mini)
                Text(text)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(1)

            case .updateProgress(let version, let percent, let speedBps, let phase):
                let pctStr = String(format: "%.0f%%", min(100, max(0, percent * 100)))
                let spdStr = speedBps > 0 ? " · \(FormatUtil.speed(speedBps))" : ""
                Text("\(phase) \(version) (\(pctStr)\(spdStr))")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(1)

            case .updateDone(let path, let fileName):
                Text("更新包已下载：\(fileName)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(1)
                Button("查看") {
                    onRevealUpdate(path)
                    onDismiss()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(p.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(p.primaryLight)
                .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 8.5)
        .background(p.surface.opacity(0.97))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(p.borderStrong, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.15), radius: 12, y: 4)
        .onHover(perform: onHoverChanged)
    }

    private func dotColor(_ p: GeZiPalette) -> Color {
        switch island.mode {
        case .notice(_, let level):
            switch level {
            case .info: return p.primary
            case .success: return p.success
            case .warning: return p.warning
            case .error: return p.danger
            }
        case .queued, .updateDone:
            return p.success
        case .stage, .updateProgress:
            return p.primary
        }
    }
}

/// Compact 60-sample real-time speed sparkline for the TasksView bottom status bar.
public struct SpeedSparklineView: View {
    @Environment(\.colorScheme) private var scheme
    public let samples: [Double]

    public init(samples: [Double]) {
        self.samples = samples
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        Canvas { ctx, size in
            guard samples.count >= 2 else { return }
            let peak = max(1024.0, samples.max() ?? 1024.0)
            let stepX = size.width / CGFloat(max(1, samples.count - 1))

            var line = Path()
            var fill = Path()
            for (idx, v) in samples.enumerated() {
                let x = CGFloat(idx) * stepX
                let y = size.height - CGFloat(min(1.0, max(0.0, v / peak))) * (size.height - 2) - 1
                if idx == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                    fill.move(to: CGPoint(x: x, y: size.height))
                    fill.addLine(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                    fill.addLine(to: CGPoint(x: x, y: y))
                }
            }
            fill.addLine(to: CGPoint(x: CGFloat(samples.count - 1) * stepX, y: size.height))
            fill.closeSubpath()

            ctx.fill(fill, with: .color(p.primary.opacity(0.18)))
            ctx.stroke(line, with: .color(p.primary), lineWidth: 1.4)
        }
        .frame(width: 78, height: 20)
    }
}

/// Native SwiftUI Markdown renderer for release notes (headings, lists, quotes, dividers, code blocks, inline bold/code).
public struct MarkdownReleaseNotesView: View {
    @Environment(\.colorScheme) private var scheme
    public let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        let blocks = parseBlocks(markdown)
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    inlineText(text)
                        .font(.system(size: level <= 2 ? 14 : 13, weight: .bold))
                        .foregroundColor(p.textPrimary)
                        .padding(.top, level <= 2 ? 4 : 2)

                case .bullet(let text):
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(p.primary)
                        inlineText(text)
                            .font(.system(size: 12.5))
                            .foregroundColor(p.textPrimary)
                    }

                case .quote(let text):
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(p.borderStrong)
                            .frame(width: 3)
                        inlineText(text)
                            .font(.system(size: 12))
                            .foregroundColor(p.textSecondary)
                    }
                    .padding(.vertical, 2)

                case .code(let code):
                    Text(code)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(p.textPrimary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(p.surfaceSunken)
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                case .divider:
                    Divider().padding(.vertical, 2)

                case .paragraph(let text):
                    inlineText(text)
                        .font(.system(size: 12.5))
                        .foregroundColor(p.textPrimary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private enum Block {
        case heading(Int, String)
        case bullet(String)
        case quote(String)
        case code(String)
        case divider
        case paragraph(String)
    }

    private func inlineText(_ raw: String) -> Text {
        if let attr = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attr)
        }
        return Text(raw)
    }

    private func parseBlocks(_ text: String) -> [Block] {
        var out: [Block] = []
        var inCode = false
        var codeBuf: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    out.append(.code(codeBuf.joined(separator: "\n")))
                    codeBuf.removeAll()
                    inCode = false
                } else {
                    inCode = true
                }
                continue
            }
            if inCode {
                codeBuf.append(rawLine)
                continue
            }
            if trimmed.isEmpty { continue }
            if trimmed == "---" || trimmed == "***" {
                out.append(.divider)
            } else if trimmed.hasPrefix("### ") {
                out.append(.heading(3, String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                out.append(.heading(2, String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                out.append(.heading(1, String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                out.append(.bullet(String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("> ") {
                out.append(.quote(String(trimmed.dropFirst(2))))
            } else {
                out.append(.paragraph(trimmed))
            }
        }
        if inCode && !codeBuf.isEmpty {
            out.append(.code(codeBuf.joined(separator: "\n")))
        }
        return out
    }
}

/// Circular user avatar with graceful fallback to hashed colored initial badge.
public struct AvatarBadgeView: View {
    @Environment(\.colorScheme) private var scheme
    public let name: String
    public let avatarUrl: String
    public let size: CGFloat

    public init(name: String, avatarUrl: String, size: CGFloat = 38) {
        self.name = name
        self.avatarUrl = avatarUrl
        self.size = size
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        let initial = name.first.map(String.init) ?? "?"
        Group {
            if let url = URL(string: avatarUrl), !avatarUrl.isEmpty {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        fallbackCircle(p: p, initial: initial)
                    }
                }
            } else {
                fallbackCircle(p: p, initial: initial)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    private func fallbackCircle(p: GeZiPalette, initial: String) -> some View {
        ZStack {
            Circle().fill(name.isEmpty ? p.surfaceSunken : p.avatarTint(for: name))
            Text(initial)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundColor(name.isEmpty ? p.textTertiary : .white)
        }
    }
}

/// Semantic SF Symbol icon by file extension.
public struct FileTypeIconView: View {
    @Environment(\.colorScheme) private var scheme
    public let name: String
    public let isDir: Bool

    public init(name: String, isDir: Bool) {
        self.name = name
        self.isDir = isDir
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        let (symbol, color) = resolve(p)
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .medium))
            .foregroundColor(color)
            .frame(width: 22)
    }

    private func resolve(_ p: GeZiPalette) -> (String, Color) {
        if isDir { return ("folder.fill", p.warning) }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mkv", "mov", "avi", "flv", "webm", "m4v", "ts":
            return ("film", p.primary)
        case "mp3", "flac", "wav", "aac", "m4a", "ogg":
            return ("music.note", Color(hex: 0x7C5CE0))
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "bmp", "svg":
            return ("photo", p.success)
        case "zip", "rar", "7z", "tar", "gz", "xz", "dmg", "iso":
            return ("archivebox", Color(hex: 0xE8845C))
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md":
            return ("doc.text", p.textSecondary)
        case "apk", "ipa", "pkg", "app", "exe":
            return ("shippingbox", p.primary)
        default:
            return ("doc", p.textTertiary)
        }
    }
}

/// Compact pan badge pill.
public struct PanBadgeView: View {
    @Environment(\.colorScheme) private var scheme
    public let kind: PanKind

    public init(kind: PanKind) {
        self.kind = kind
    }

    public var body: some View {
        let p = GeZiPalette.for(scheme)
        Text(kind.shortName)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundColor(p.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(p.primaryLight)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}
