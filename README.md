# 鸽子下载 for macOS Faster（GeZi-downloader-macOS-faster）

> **原生 macOS 四网盘满速下载器（v2.5.1 引擎升级版）** —— 夸克 / UC / 阿里云盘 / 迅雷云盘。
> 基于 [sumomoshinqi/GeZi-downloader-macOS](https://github.com/sumomoshinqi/GeZi-downloader-macOS)（v2.4.4 原生 Swift 移植版）演进，完整迁移原版 Windows [huaotem-bot/GeZi-downloader](https://github.com/huaotem-bot/GeZi-downloader) **v2.4.5 → v2.5.1** 的新一代下载引擎、多网盘协议修复与核心界面体验；保持 **100% 原生 Swift（SwiftUI + AppKit + Network.framework + WebKit + Vision + CryptoKit）** 架构，**零外部第三方代码依赖**。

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

## 🎯 为什么要重构这个版本？

原 macOS 移植版基于 Windows `v2.4.4`，实际日常下载时存在明显的**限速与带宽跑不满**问题（实测最高往往只有 **10～20 MB/s** 左右）：
- 旧版所有分片请求均为单次 `NWConnection` 短连接（`Connection: close`），高并发握手开销大，缺少 HTTP/2 多连接池与按域名协议自适应；
- 夸克 512 路并发在多任务场景下会被错误拆成 256 路；
- 旧版慢速看门狗取消逻辑存在缺陷，无法真正中断卡死的慢连接；
- `URLSession` / 代理通道采用逐字节读取循环，高吞吐下 CPU 损耗高、容易掉速。

为此，本项目将 Windows 原版作者在 **`v2.4.5` ～ `v2.5.1`** 中打磨的新一代下载引擎、四网盘协议修复与核心稳定性改进完整移植到了 macOS 原生 Swift 工程中。实机验证下，同等网络环境**下载速度可从旧版 10 余 MB/s 提升至 ~100 MB/s 满速跑满带宽**。

> 下文带有 **⭐️** 标记的条目，均为本次相对原版 macOS `v2.4.4` 新增或重构优化的核心能力。

---

## 📸 界面预览（macOS 原生 Retina 实机截图）

| 分享链接解析与多选下载（浅色模式） | 高并发多段分片任务与脱敏日志（深色模式） |
|---|---|
| ![下载页](docs/screenshots/01-download-light.png) | ![任务页](docs/screenshots/02-tasks-dark.png) |

| 四网盘账号中心与协议能力（深色模式） | 三档并发、磁盘检测与 IINA 边下边播（浅色模式） |
|---|---|
| ![账号中心](docs/screenshots/03-login-dark.png) | ![设置页](docs/screenshots/04-settings-light.png) |

---

## ✨ 核心特性

### 高并发原生下载引擎
- **⭐️ 按 Host 自适应 H2 / H1 多连接池（`AdaptiveChunkTransport`）**：零第三方依赖原生实现多实例 `URLSession` HTTP/2 连接池 + `NWConnection` HTTP/1.1 通道，按域名自动协商最优协议（设置页支持按网盘指定 `自动 / H1 / H2`），并将 `URLSession` 流式读取重写为零拷贝 `URLSessionDataDelegate` 块级读取，彻底释放千兆带宽
- **⭐️ 修复并发被腰斩与慢速看门狗 Bug**：修复夸克 512 路多任务被误拆成 256 路的问题，以及旧版 `SlowWatchdog` 无法真正取消底层分片流的缺陷；提供 **标准（512）/ 输出（1024）/ 超载（2048）** 三档速度档位（夸克默认 512 / UC 默认 256 / 阿里云盘默认 64 / 迅雷云盘默认 8）
- **⭐️ AIMD 整体限速判定与持久化全局限速**：内置 `AdaptiveThrottleDetector`（均值/方差基线 + 两轮滞回）在触发网盘限速时自动降并发并切分大尾片；新增 `GlobalRateLimiter` 令牌桶全局限速（立即落盘生效）与 2 秒平滑速度统计
- **⭐️ 卡 99% 收尾全方位保护与自动重试**：新增 0 B/s 强制换连、收尾 8 KB / 16 KB 精细窃取与 `ChunkSplitAccounting` 精确字节对账、单任务 0 B/s 自动换链、产物级停滞看门狗、下载前磁盘空间检查、暂停前门禁、长度不符保留文件防死循环，以及连接类失败 **3 分钟 × 2 轮** 自动重试
- **⭐️ 统一共写、物理盘 HDD 并发封顶与可配置写缓存**：POSIX `pwrite` 共享文件落盘 + 4 MB 连续段合并写，IOKit 自动识别 SSD/HDD 并按物理卷聚合限制机械盘并发（默认 32 路，支持手动指定 `自动 / SSD / HDD`），支持内存写盘缓存手动配置（`自动 / 64 / 128 / 256 / 512 MB`）
- **⭐️ 1 秒诚实刷盘续传、ETag 宽容与加密直链兜底**：先确认写盘排空再原子写入 `.geziresume`（附 CRC-32 校验与旧档归档）；换 CDN 节点导致 ETag 变化时只要源文件指纹一致不再清空进度；直链与请求头经 `LinkSnapshot` 加密落盘，重新取链失败也能继续续传；支持 403 动态续链与「取消」即刻清理残留
- **快速 / 严格双模校验**：默认毫秒级结构与长度校验；严格模式支持多算法流式哈希校验（SHA-256 / SHA-1 / MD5）与 4 段随机 Range 抽样校验

### 四网盘协议与多账号体验
| 网盘 | 免转存下载 | 登录方式 | 协议要点与 v2.5.1 升级 |
|---|---|---|---|
| **夸克网盘** | ✅ 支持 | 原生 App 扫码 / 内嵌登录 / 粘贴 Cookie | 原生 TLS 1.3 直连；**⭐️ 支持 `#/list/share/<fid>` 哈希子目录与提取码解析、多端点直链剩余有效期择优（过滤 `<10 分钟` 短命链）、`__puus` 轮换回写账号库、中转目录与旧版 `GeZi临时转存_*` 清理** |
| **阿里云盘** | ❌ 需转存（自动清理） | 内嵌登录 / 粘贴 `refresh_token` | 纯 Swift 256 位 `secp256k1` 设备签名、SHA-1 校验；**⭐️ 全局单飞 `AliyunRefreshCoordinator` 防止并发刷新失效、三级取链回退（legacy → `domain_id` PDS → OpenAPI）、严格转存校验与自适应轮询、异常不漏删临时目录、设备上限明确提示、每账号独立 `WKWebsiteDataStore` 续期与 `user_id` 核对** |
| **UC 网盘** | ✅ 支持 | 内嵌登录 / 粘贴完整 Cookie | `pc-api.uc.cn`、`x-csrf-token`、`POST v2/detail`；**⭐️ 补齐 `~U_C...~` 口令解析、Cookie 校验与轮换回写对齐** |
| **迅雷云盘** | ❌ 需转存（自动清理） | 内嵌登录 / 短信登录 / 账号密码 / 令牌 | 10 轮 MD5 风控签名、`WKWebView` 自动采集 `captcha_token`；**⭐️ 6 段 `xlrec:` 隔离 Web/App OAuth、连续 2 次 400 续期止损、手动续期清冷却、续传复用 `SavedFid` 防重复转存、默认并发收敛至 8 路** |

- **⭐️ 真实账号 ID 隔离与防串家**：通过 `AccountIdentity`（`aid > uid > pus > ctk`）归并去重，删除任意网盘账号绝不影响当前其他已登录网盘；登录页新增「当前状态」栏，Token 型网盘（阿里 / 迅雷）过期显示琥珀色 **「需续期」** 与一键 **「续期」** 按钮，Cookie 型网盘不误显续期；统一手动登录窗互斥防并发开窗
- **⭐️ 提取码统一、三态分享探测与脏数据清洗**：提取码输入框优先且自动从链接回填；分享探测严格区分失效 / 提取码错 / 限流 / 需登录，不再误标有效分享为「已失效」；历史与收藏自动清洗脏记录；遇到百度网盘链接给出友好提示

### macOS 原生体验与界面升级
- **⭐️ 待取链队列与千级任务流式加载**：未轮到取链的任务即刻展示为「等待取链 / 正在取链」并写入未完成记录，重启后原地续传不重复；大目录按 40 条/批流式加入不卡界面；任务页支持网盘 + 任务组二级分组与通栏底部状态栏（等待取链数、2 秒平滑总速、60 秒速度曲线、简单/详细日志切换）
- **⭐️ 浏览记忆与防闪回**：每家网盘记住上次浏览目录，切换网盘不再回根目录且彻底消除旧网盘文件闪回；修复子目录面包屑少一层问题
- **⭐️ 顶部灵动岛 + 独立置顶通知条**：顶部灵动岛支持悬停暂停与更新下载进度展示；新增右下角独立浮动 `NotifyToast`，主窗口最小化时也能收到续期失败/设备上限等关键提醒
- **⭐️ 无缝升级与检查更新增强**：保留旧版配置与钥匙串主密钥向下兼容迁移（无需重登夸克）；检查更新改为 10 分钟节流（失败亦计）、支持 GitHub API 限流网页回退、Markdown 更新日志渲染，以及 GitHub / 夸克独立更新包下载
- **凭证安全加密 & 会话隔离**：macOS Keychain + CryptoKit `AES-256-GCM` 加密持久化；各网盘（及阿里云盘各账号）独立 `WKWebsiteDataStore(forIdentifier:)`，不污染 Safari
- **原生二维码识别 & 边下边播**：Apple `Vision` + `CoreImage` 支持 `⌘V` 粘贴截图/拖拽识码；MP4 尾部 `moov` 优先预取与缓冲救援，自动检测 **IINA / VLC** 边下边播（⭐️ 机械硬盘自动叠加毛玻璃提示禁用）
- **菜单栏常驻 + 悬浮小窗 + 防休眠 + 诊断**：`NSStatusItem` 实时网速、`NSPanel` 置顶悬浮小窗、`IOKit` 防休眠断言、30 天风控参谋，以及一键导出含限速与协议策略的脱敏诊断报告；直链导出支持文件卡片预览、保存文件与 `aria2c` / `curl` / Motrix / 纯直链 5 种格式

---

## 🖥 系统要求

| 项目 | 要求 |
|---|---|
| 操作系统 | **macOS 14.0 (Sonoma) 或更高版本** |
| 处理器架构 | Apple Silicon (`arm64`) 与 Intel (`x86_64`) 均支持 |
| 构建环境（源码编译） | Xcode 15.3+ 或 Swift 5.9+ Command Line Tools |
| 播放器（可选） | **IINA** 或 **VLC**（仅边下边播功能推荐安装） |

---

## 🚀 安装与运行

### 方式一：下载预编译发行包（推荐）

1. 前往 [Releases](https://github.com/zhaobeichen-cn/GeZi-downloader-macOS-faster/releases) 下载对应架构的 `GeZi-v2.5.1-macos-arm64.dmg` 或 `.zip`
2. 将 `GeZi.app` 拖入 `/Applications` 文件夹（无缝兼容继承旧版 `v2.4.4` 本地配置与夸克登录态）
3. 首次打开若 macOS 提示「未验证的开发者」（开源自签名应用未购买 Apple 公证证书），请在终端执行：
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

# 5. 直接运行 macOS 应用
swift run -c release GeZi

# 6. 打包 .app / .zip / .dmg + SHA256SUMS.txt + CycloneDX 1.5 SBOM
python3 tools/package_release.py --out artifacts
```

---

## 🧱 项目结构

```text
GeZi-downloader-macOS-faster/
├── Package.swift                       # SwiftPM 工程定义（零外部依赖）
├── Sources/
│   ├── GeZiCore/                       # 核心模型、AccountIdentity、三态探测、纯 Swift secp256k1、Keychain 加密、调度规则
│   ├── GeZiProviders/                  # 夸克 / UC / 阿里云盘 / 迅雷四网盘协议、OAuth 单飞续期、口令与二维码服务
│   ├── GeZiDownloadEngine/             # ⭐️ 自适应 H2/H1 连接池、AIMD 限速、全局限速、共写缓冲、诚实刷盘续传、MP4 moov、校验器
│   ├── GeZiProbe/                      # 命令行自检与网盘连通性探测工具（gezi-probe）
│   └── GeZiApp/                        # 原生 SwiftUI + AppKit 界面、待取链队列、灵动岛/悬浮通知、菜单栏与 WKWebView 登录
├── Tests/GeZiTests/                    # 37 项 XCTest 单元测试、MockHttpServer 契约、下载引擎与 v2.5.1 回归测试
├── Resources/                          # Info.plist 与应用图标源图
├── tools/package_release.py            # macOS 发布打包（.app/.zip/.dmg/SHA256/AGPL SBOM/隐私门禁）
├── docs/                               # 架构说明、多网盘协议文档、测试与发布检查清单
├── .github/workflows/build.yml         # macOS CI 门禁（构建 + 测试 + 打包）
├── RELEASE-2.5.1-macOS.md              # v2.5.1 引擎升级发布说明
├── LICENSE                             # GNU Affero General Public License v3.0 全文
├── THIRD-PARTY-NOTICES.md              # 上游声明、零依赖替代说明与开源致谢
└── 使用手册.md                          # macOS 版完整中文使用手册
```

---

## 🙏 特别致谢

本项目的实现完全站在两位优秀开源作者的肩膀之上，在此致以诚挚感谢：

- **Windows 原版作者 Yi Yuan（[huaotem-bot/GeZi-downloader](https://github.com/huaotem-bot/GeZi-downloader)）**：感谢原作者持续打磨并开源如此扎实的高并发多网盘下载引擎（`v2.4.5` ～ `v2.5.1` 的 H2/H1 自适应架构、卡 99% 收尾保护、协议细节与账号隔离设计是本次满速突破的核心来源）。
- **macOS 原生版原作者 sumomoshinqi（[sumomoshinqi/GeZi-downloader-macOS](https://github.com/sumomoshinqi/GeZi-downloader-macOS)）**：感谢原作者以零外部依赖的纯 Swift + SwiftUI + AppKit 架构完成了高质量的 macOS `v2.4.4` 初版移植（含纯 Swift `secp256k1`、Keychain 加密、菜单栏与悬浮小窗等），让后续向 `v2.5.1` 演进拥有了极其干净稳固的工程基础。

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

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU Affero General Public License for more details.

You should have received a copy of the GNU Affero General Public License
along with this program.  If not, see <https://www.gnu.org/licenses/agpl-3.0>.
```

- 依据 **AGPL-3.0 第 5 条与第 13 条**：任何对本项目的修改、重新分发或作为网络服务对外提供，均必须以 AGPL-3.0（或更新版本）公开完整源代码并保留全部版权与修改声明。
- 完整的上游声明、Apple 系统框架说明以及开源参考致谢（含 `huaotem-bot/GeZi-downloader`、`sumomoshinqi/GeZi-downloader-macOS`、`LinkSwift`、`YunX`、`wenxi`、`QuarkDownloader` 等）请参阅 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。

---

## ⚠️ 免责声明

1. 本项目**仅供学习与技术研究**使用。
2. 本项目调用各网盘非公开客户端/网页接口，可能随网盘服务端变更而失效。
3. 请勿将本软件用于**商业用途**，或用于**侵犯他人版权 / 违反服务条款**的行为。
4. 使用者应自行承担因使用本软件产生的一切后果，原版作者与移植维护者均不承担任何责任。
5. 下载内容的版权归原权利人所有，请严格遵守所在地区法律法规。
