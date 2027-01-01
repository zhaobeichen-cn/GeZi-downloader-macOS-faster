# 鸽子下载 for macOS Faster（GeZi-downloader-macOS-faster）

> **原生 macOS 四网盘满速下载器（v2.5.1 引擎升级版）** —— 夸克 / UC / 阿里云盘 / 迅雷云盘。
> 基于 [sumomoshinqi/GeZi-downloader-macOS](https://github.com/sumomoshinqi/GeZi-downloader-macOS)（v2.4.4 原生 Swift 移植版）演进，重点将原版 Windows [huaotem-bot/GeZi-downloader](https://github.com/huaotem-bot/GeZi-downloader) **v2.4.5 → v2.5.1** 的新一代下载引擎、多网盘协议修复与核心界面体验完整迁移至 **100% 原生 Swift（零第三方外部依赖）** 架构。

<p align="center">
  <img src="Resources/app-logo.png" width="120" alt="鸽子下载 for macOS Faster">
</p>
<p align="center">
  <img src="https://img.shields.io/badge/Version-v2.5.1-blue" alt="Version v2.5.1">
  <img src="https://img.shields.io/badge/macOS-14.0%2B-blue" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Swift-5.9%2B-orange" alt="Swift 5.9+">
  <img src="https://img.shields.io/badge/Dependencies-0%20External-brightgreen" alt="Zero Dependencies">
  <img src="https://img.shields.io/badge/License-AGPL--3.0--or--later-red" alt="AGPL-3.0-or-later">
</p>

---

## 🎯 为什么要做这个版本？

原 macOS 移植版基于 Windows `v2.4.4`，在实际使用中存在明显的**限速与带宽跑不满**问题（实测下载速度常常卡在 **10～20 MB/s** 左右）：
- 旧版每片请求均走单次 `NWConnection` 短连接（`Connection: close`），高并发下握手损耗大且缺少 HTTP/2 连接池自适应；
- 夸克 512 路并发在多任务场景下会被错误拆成 256 路；
- 旧版慢速看门狗取消逻辑存在缺陷，无法真正驱逐拖后腿的慢连接；
- 代理 / `URLSession` 通道采用逐字节读取循环，CPU 开销高且容易掉速。

为此，本项目**重点迁移了 Windows 原版作者在 `v2.4.5` ～ `v2.5.1` 中打磨成熟的新一代下载引擎与核心稳定性改进**。在 macOS 实机验证中，同等网络环境下下载速度可从旧版的 **10 余 MB/s 提升至 ~100 MB/s 满速跑满带宽**。

---

## 🚀 本次从上游 v2.4.4 → v2.5.1 迁移的核心功能

### 1. 新一代下载引擎与极致稳定性
- **按 Host 自适应 H2 / H1 多连接池（`AdaptiveChunkTransport`）**：零第三方依赖原生实现多 `URLSession` HTTP/2 连接池 + `NWConnection` HTTP/1.1 通道，按域名自动识别 `H2 / H1` 协议（支持在设置页按网盘手动指定 `自动 / H1 / H2`），并重写 `URLSessionDataDelegate` 零拷贝块级流式传输。
- **修复并发被腰斩与慢连接拖尾**：修复夸克 512 路误拆成 256 路的调度问题，统一并发上限为 **标准（512）/ 输出（1024）/ 超载（2048）** 三档；修复慢速看门狗无法真正取消分片流的 Bug。
- **AIMD 整体限速判定与全局限速**：引入 `AdaptiveThrottleDetector`（均值/方差基线 + 两轮滞回）在触发网盘限速时自适应降并发并切分大尾片；新增持久化全局限速令牌桶（`GlobalRateLimiter`）与 2 秒平滑速度显示。
- **卡 99% 收尾全方位保护**：新增 0 B/s 强制换连、收尾 8 KB / 16 KB 精细窃取与精确字节对账（`ChunkSplitAccounting`）、单任务 0 B/s 自动换链、产物级停滞看门狗、下载前磁盘空间检查、暂停前门禁、长度不符保留文件防死循环，以及连接类失败 **3 分钟 × 2 轮** 自动重试。
- **1 秒诚实刷盘续传 & ETag 宽容**：先刷盘确认排空再写 `.geziresume`（附 CRC-32 校验与旧档归档），换 CDN 节点导致 ETag 变化时只要源文件指纹一致不再清空进度；支持直链与请求头加密落盘（`LinkSnapshot`），重新取链失败也能离线续传。
- **物理盘 HDD 并发封顶与可配置写缓存**：按物理卷聚合限制机械硬盘并发（默认 32 路、仅向下收敛），支持手动指定盘型（自动 / SSD / HDD）与可配置内存写盘缓存（自动 / 64 / 128 / 256 / 512 MB）。

### 2. 四网盘协议升级（夸克 & 阿里云盘重点强化）
- **夸克网盘**：支持 `#/list/share/<fid>` 哈希子目录与参数提取码解析、多端点直链剩余有效期择优（过滤 `<10 分钟` 短命链接）、`__puus` 轮换回写账号库、中转目录与旧版 `GeZi临时转存_*` 清理、更新包先转存再下载完成才清理。
- **阿里云盘**：新增全局单飞 `AliyunRefreshCoordinator` 防止并发刷新踩爆单次 `refresh_token`、三级取链回退（legacy → `domain_id` PDS → OpenAPI）、严格转存校验 + 根目录缓存 + 自适应轮询、异常/取消不泄漏临时文件夹、设备数上限明确提示与设备 ID 保护、每账号独立 `WKWebsiteDataStore` 续期与 `user_id` 校验。
- **UC & 迅雷云盘**：UC 补齐 `~U_C...~` 口令与 Cookie 校验对齐；迅雷新增 6 段 `xlrec:` 隔离 Web/App OAuth、连续 2 次 400 续期止损、手动续期清冷却、续传复用 `SavedFid` 防重复转存、默认并发调整为 8 路。
- **统一解析体验**：提取码输入框优先且自动从链接回填；三态分享探测（不再把提取码错误 / 412 / 限流 / 未登录误标为「已失效」）；历史与收藏脏数据自动清洗；百度网盘链接友好提示。

### 3. 账号体系、任务队列与界面体验升级
- **真实账号 ID 隔离与防串家**：通过 `AccountIdentity`（`aid > uid > pus > ctk`）去重归并账号，删除任意网盘账号绝不影响当前其他已登录网盘；登录页新增「当前状态」总览栏，Token 型网盘（阿里/迅雷）过期显示琥珀色 **「需续期」** 与一键 **「续期」** 按钮，Cookie 型网盘不误显续期；统一手动登录窗互斥防并发开窗。
- **待取链队列与流式加载**：未轮到取链的任务即刻显示为「等待取链 / 正在取链」并写入未完成记录，重启后原地续传不重复；千级任务按 40 条/批流式加入不卡界面；任务页新增网盘+任务组二级分组与通栏底部状态栏（等待取链数、2 秒平滑总速、60 秒实时曲线、简单/详细日志切换）。
- **浏览记忆与界面适配**：每家网盘记住上次浏览目录、消除切换网盘旧文件闪回、修复面包屑少一层；升级顶部灵动岛 + 独立右下角置顶通知条；设置页新增下载目录更改/打开、每网盘协议切换、全局限速、写盘缓存与机械盘播放器毛玻璃遮罩；更新弹窗支持 Markdown 渲染、10 分钟节流（失败亦计）、GitHub 限流网页回退与 GitHub / 夸克独立下载。

---

## 📸 界面预览（macOS 原生 Retina 实机截图）

| 分享链接解析与多选下载（浅色模式） | 高并发多段分片任务与脱敏日志（深色模式） |
|---|---|
| ![下载页](docs/screenshots/01-download-light.png) | ![任务页](docs/screenshots/02-tasks-dark.png) |

| 四网盘账号中心与协议能力（深色模式） | 三档并发、磁盘检测与 IINA 边下边播（浅色模式） |
|---|---|
| ![账号中心](docs/screenshots/03-login-dark.png) | ![设置页](docs/screenshots/04-settings-light.png) |

---

## 🖥 系统要求

| 项目 | 要求 |
|---|---|
| 操作系统 | **macOS 14.0 (Sonoma) 或更高版本** |
| 处理器架构 | Apple Silicon (`arm64`) 与 Intel (`x86_64`) 均支持 |
| 构建环境（源码编译） | Xcode 15.3+ 或 Swift 5.9+ Command Line Tools |
| 播放器（可选） | **IINA** 或 **VLC**（仅边下边播功能推荐安装） |

---

## 📦 安装与运行

### 方式一：下载预编译发行包（推荐）

1. 前往 [Releases](https://github.com/zhaobeichen-cn/GeZi-downloader-macOS-faster/releases) 下载对应架构的 `GeZi-v2.5.1-macos-arm64.dmg` 或 `.zip`
2. 将 `GeZi.app` 拖入 `/Applications` 文件夹（无缝兼容继承旧版 v2.4.4 本地配置与夸克登录态）
3. 首次打开若 macOS 提示「未验证的开发者」，请在终端执行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/GeZi.app
   ```
   或在「系统设置 → 隐私与安全性」中点击「仍要打开」

### 方式二：从源码构建、测试与打包

```bash
# 1. 克隆仓库
git clone https://github.com/zhaobeichen-cn/GeZi-downloader-macOS-faster.git
cd GeZi-downloader-macOS-faster

# 2. 编译 Release 版本（0 错误 0 警告）
swift build -c release

# 3. 运行全部 37 项自动化单元测试、协议契约测试与下载引擎集成测试
swift test

# 4. 运行核心自检工具
.build/release/gezi-probe selfcheck

# 5. 打包 .app / .zip / .dmg + SHA256SUMS.txt + CycloneDX 1.5 SBOM
python3 tools/package_release.py --out artifacts
```

---

## 🙏 特别致谢

本项目的实现完全站在两位优秀开源作者的肩膀之上，在此致以诚挚感谢：

- **Windows 原版作者 Yi Yuan（[huaotem-bot/GeZi-downloader](https://github.com/huaotem-bot/GeZi-downloader)）**：感谢原作者持续迭代并开源如此扎实的高并发多网盘下载引擎（`v2.4.5` ～ `v2.5.1` 的 H2/H1 自适应架构、卡 99% 收尾保护、协议细节与账号隔离设计是本次满速突破的核心来源）。
- **macOS 原生版原作者 sumomoshinqi（[sumomoshinqi/GeZi-downloader-macOS](https://github.com/sumomoshinqi/GeZi-downloader-macOS)）**：感谢原作者以零外部依赖的纯 Swift + SwiftUI + AppKit 架构完成了高质量的 macOS v2.4.4 初版移植（含纯 Swift `secp256k1`、Keychain 加密、菜单栏与悬浮小窗等），让后续向 v2.5.1 演进有了极其干净稳固的工程基础。

---

## 📜 许可证与版权声明

本项目延续上游许可证，以 **GNU Affero General Public License v3.0 or later（AGPL-3.0-or-later）** 开源发布，完整条款见 [LICENSE](LICENSE)。

```text
GeZi for macOS Faster —— 多网盘下载器 (Multi-cloud downloader for macOS)
Copyright (C) 2026 Yi Yuan (Original GeZi-downloader for Windows)
Copyright (C) 2026 sumomoshinqi (macOS v2.4.4 native port)
Copyright (C) 2026 zhaobeichen-cn (GeZi-downloader-macOS-faster v2.5.1 upgrades)

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.
```

完整上游声明与零外部依赖说明请参阅 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。

## ⚠️ 免责声明

本项目仅供个人学习与技术研究使用，请勿用于商业用途或侵犯他人版权与违反网盘服务条款的行为。
