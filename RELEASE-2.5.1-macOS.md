# GeZi for macOS Faster v2.5.1 发布说明

基于 macOS 原生初版 [sumomoshinqi/GeZi-downloader-macOS v2.4.4](https://github.com/sumomoshinqi/GeZi-downloader-macOS) 演进，完整迁移 Windows 原版 [huaotem-bot/GeZi-downloader v2.5.1](https://github.com/huaotem-bot/GeZi-downloader/releases/tag/v2.5.1)（跨越 `v2.4.5`、`v2.5.0`、`v2.5.1`）的新一代下载引擎、四网盘核心修复与界面升级。

> **为什么重构升级？** 旧版 macOS 2.4.4 在实际下载中容易受限于短连接握手、夸克 512→256 并发拆半与看门狗取消失效，速度常卡在十余 MB/s。迁移 Windows 原版 v2.5.1 下载引擎并修复上述瓶颈后，**实机实测可将下载速度提升至 ~100 MB/s 满速跑满带宽**。

## 核心亮点

### 1. ⭐️ 新一代下载引擎与速度突破
- **⭐️ 按 Host 自适应 H2 / H1 多连接池**：原生零依赖实现多 `URLSession` HTTP/2 连接池 + `NWConnection` HTTP/1.1 通道，按域名自动协商协议（支持设置页按网盘选择 `自动 / H1 / H2`），重写 `URLSessionDataDelegate` 零拷贝块级流式读取。
- **⭐️ 修复夸克并发腰斩与看门狗 Bug**：修复夸克 512 路被误拆为 256 路及 `SlowWatchdog` 无法真正取消底层流的问题；三档速度上限统一对齐为 **标准 512 / 输出 1024 / 超载 2048**。
- **⭐️ 卡 99% 收尾全方位保护**：0 B/s 强制换连、8 KB / 16 KB 尾部精细窃取与 `ChunkSplitAccounting` 精确字节对账、单任务一次 0 B/s 自动换链、产物级停滞看门狗、下载前磁盘空间检查、暂停前门禁、长度不符保留文件防死循环，以及连接失败 **3 分钟 × 2 轮** 自动重试。
- **⭐️ 1 秒诚实刷盘续传 & 限速自调**：先确认写盘排空再写 `.geziresume`（附 CRC-32 校验与归档保护），CDN 换节点 ETag 变化不再清空进度，支持直链与请求头加密落盘离线续传；引入 `AdaptiveThrottleDetector` 限速自降并发、持久化全局限速令牌桶、物理盘 HDD 并发封顶（默认 32）与可配置写盘缓存。

### 2. ⭐️ 四网盘协议升级（夸克 / 阿里重点强化）
- **⭐️ 夸克网盘**：支持 `#/list/share/<fid>` 哈希子目录与参数提取码、多端点直链剩余有效期择优、`__puus` 轮换回写、中转目录与旧版 `GeZi临时转存_*` 清理、更新包先转存再下载完成才清理。
- **⭐️ 阿里云盘**：全局单飞 `AliyunRefreshCoordinator` 防止并发踩爆单次 `refresh_token`、三级取链回退（legacy → `domain_id` PDS → OpenAPI）、严格转存校验 + 根目录缓存 + 自适应轮询、异常不泄漏临时目录、设备上限提示与设备 ID 保护、每账号独立 `WKWebsiteDataStore` 续期与 `user_id` 核对。
- **⭐️ UC & 迅雷云盘**：UC 补齐 `~U_C...~` 口令与 Cookie 校验对齐；迅雷 6 段 `xlrec:` 隔离 Web/App OAuth、连续 2 次 400 续期止损、手动续期清冷却、续传复用 `SavedFid` 防重复转存、默认并发调至 8 路。

### 3. ⭐️ 账号体系、待取链队列与界面升级
- **⭐️ 真实 ID 账号隔离**：基于 `AccountIdentity` 去重防重，删除别家账号不再误清当前网盘；登录页新增「当前状态」栏（阿里/迅雷过期显示琥珀色「需续期」与一键「续期」），统一手动登录窗互斥。
- **⭐️ 待取链队列 & 浏览记忆**：未轮到取链的任务即刻显示「等待取链 / 正在取链」并持久化支持原地续传，千级任务 40 条/批流式加载；每家网盘记住上次浏览目录、消除切网盘旧列表闪回、修复面包屑少一层；通栏底部状态栏含等待取链数、2 秒平滑速度、60 秒实时曲线与简单/详细日志切换。
- **⭐️ 无缝兼容旧版升级**：保留原配置与旧版钥匙串主密钥向下兼容迁移，安装后无需重新扫码即可复用现有夸克登录态。

## 特别致谢

衷心感谢 Windows 原版作者 **Yi Yuan**（[huaotem-bot/GeZi-downloader](https://github.com/huaotem-bot/GeZi-downloader)）以及 macOS 原生初版作者 **sumomoshinqi**（[sumomoshinqi/GeZi-downloader-macOS](https://github.com/sumomoshinqi/GeZi-downloader-macOS)），本项目严格延续 **AGPL-3.0-or-later** 开源协议并完整保留上游版权声明。

## 安装与校验

下载下方 `.dmg` 或 `.zip`，将 `GeZi.app` 拖入 `/Applications`。首次运行若遇 macOS 未公证拦截，请在终端执行：

```bash
xattr -dr com.apple.quarantine /Applications/GeZi.app
```

### SHA-256 校验值

```text
GeZi-v2.5.1-macos-arm64.dmg  20a209496cc9b633ec43083e99afc3b90ffef1b18e3c56885d558a8c263dc9ef
GeZi-v2.5.1-macos-arm64.zip  b6b4e0fd3ff77cafdce9aced26a5ca1ba478a227c48fdadbecd928f0c1fe479d
```
