<div align="center">

# 📬 MailTranslatorHUD

**macOS 原生轻量、沉浸式 Apple Mail 邮件双语贴边翻译与 AI 辅助沟通工具**

[![Platform](https://img.shields.io/badge/Platform-macOS%2014.0%2B-blue?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6.0%20%2F%205.9-orange?logo=swift)](https://swift.org)
[![Download DMG](https://img.shields.io/github/v/release/Oneideals/MailTranslatorHUD?color=blue&label=Download%20DMG&logo=apple)](https://github.com/Oneideals/MailTranslatorHUD/releases/latest)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Status](https://img.shields.io/badge/Status-Active-brightgreen.svg)]()

*Native SwiftUI • Zero-Intrusion AppleScript • Magnetic Snapping HUD • AI Summaries & Drafts*

[📥 快速下载安装包 (Releases)](https://github.com/Oneideals/MailTranslatorHUD/releases/latest) • [English](#english-overview) • [中文说明](#中文说明)

</div>

---

## 中文说明

### 💡 为什么开发 MailTranslatorHUD？

在 macOS 14 (Sonoma) 及更新的 macOS 15 (Sequoia) 中，苹果彻底废弃了传统的 Mail.bundle 插件注入机制；而官方新的 `MailKit` 框架严厉禁止在“阅读邮件（Message Viewer）”内部注入任何自定义 DOM/UI。

**MailTranslatorHUD** 采用合法合规、极度优雅的架构方案：
1. **零侵入通信**：基于 macOS 标准 Apple Events 自动化协议提取当前正在查看的邮件正文，无需关闭 SIP（系统完整性保护），不修改原始邮件内容；
2. **磁吸贴边悬浮窗 (Magnetic Snapping HUD)**：智能计算 Mail.app 窗口坐标与屏幕可用区域，以原生磨砂毛玻璃材质无缝贴合吸附在邮件窗口右侧；
3. **整封长邮件双语对照**：分段智能语义聚合，鼠标悬浮右上角浮层快速复制，彻底杜绝文字折行抖动（Zero Layout Shift）；
4. **AI 核心速览与待办提炼**：一句话直击邮件主旨，自动提取截止日期与 Action Items；
5. **智能回复草稿 + 原生回写**：生成 3 种不同语气的回复模板，点击「在 Mail 中回复」直接在 Mail.app 自动打开回复窗口并填入草稿！

---

### ✨ 核心特性

- ⚡️ **快捷呼出 (⌥ + T / Option + T)**：在 Mail 中点击任意邮件，一键自动提取并翻译。
- 🔄 **阅读伴随与固定显示**：默认在 Mail 阅读时显示、切到无关应用时收起；可切换固定显示。手动关闭后保持关闭，菜单栏或快捷键可重新打开；操作浮窗与设置页时不会因 Mail 失焦而被打断。
- 🧲 **智能贴边磁吸**：高度自适应贴合 Mail 窗口，随 Mail 窗口移动贴合，右侧空间不足自动智能停靠左侧。
- 📑 **三种呈现视图**：
  - **逐段双语对照**：原文与译文段落级排版，右上角 Overlay 复制按钮平滑淡入淡出；
  - **仅看译文**：沉浸式阅读译文，支持一键复制整篇译文；
  - **AI 摘要 & 快捷回复**：要旨提炼 + 待办清单 + 3 种语气一键调起回信。
- 🌐 **灵活的多模型支持**：
  - 支持 **Google Antigravity (本地 AGy ACP)**：复用一个常驻的 `agy acp` 进程（JSON-RPC over NDJSON），免 API Key、零额外配置，驱动本机可用的 Gemini 4 Hydrogen 系列模型；
  - 支持 **DeepSeek**（高性价比推荐）、**OpenAI (GPT-4o / GPT-4o-mini)**、任何兼容 OpenAI 的自定义端点（支持深度推理/长文本模型）；
  - 内置 **离线演示模式 (Mock Engine)**，无需 API Key 也能开箱体验完整闭环。
- ⏱️ **在线翻译渐进展示**：默认两路受控并发，优先翻译前两段；支持真实 SSE 增量预览、上下文段落缓存，成功段落不因其他批次失败而丢失。AI 摘要按需生成，不与正文并行争抢请求。

---

### 📥 下载与安装

#### 方式 1：直接下载安装包（推荐）
前往 [GitHub Releases 最新页面](https://github.com/Oneideals/MailTranslatorHUD/releases/latest)，下载：
- **`MailTranslatorHUD-v1.0.0.dmg`**：双击挂载后，将 `MailTranslatorHUD.app` 拖入 `Applications` 应用程序文件夹即可使用。
- **`MailTranslatorHUD-v1.0.0.zip`**：解压即用。

> [!TIP]
> 首次打开时，如遇 macOS 提示“无法打开，因为无法验证开发者”，请在终端执行一次以下命令移除隔离属性：
> ```bash
> xattr -cr /Applications/MailTranslatorHUD.app
> ```

#### 方式 2：从源码一键构建
```bash
git clone https://github.com/Oneideals/MailTranslatorHUD.git
cd MailTranslatorHUD
./Scripts/build_app.sh
open MailTranslatorHUD.app
```

---

### ⌨️ 快捷操作

- `⌥ + T` (Option + T)：抓取当前选中的邮件并贴边展开 HUD；
- **点击顶部状态栏图标**：快速切换显示 / 隐藏悬浮面板；
- **右键状态栏图标**：呼出主菜单（偏好设置、关于、退出）；
- **悬浮窗右上角 ⚙️**：配置你的 DeepSeek / OpenAI API Key 或自定义接口。

---

### Mail 打开联动与窗口设置

在 **偏好设置 → 窗口交互选项** 中分别控制：

- **自动显示与收起**（默认开启）：默认“阅读伴随”，仅 Mail 在前台且有可见、非最小化的阅读 viewer 窗口时自动显示；操作 HUD 或设置页属于同一交互范围，不会因为点击译文而收起。切到无关应用、隐藏 Mail、关闭阅读窗口或退出 Mail 时自动收起。
- **固定显示**：阅读窗口可用时，即使切到其他应用仍保留 HUD；Mail 隐藏、阅读窗口关闭或 Mail 退出时仍会收起。可关闭自动贴边后手动摆放；置顶由独立开关控制。
- **手动关闭优先**：菜单栏隐藏、HUD 顶部关闭按钮及原生红色关闭按钮均抑制后续自动弹出。普通激活、解除隐藏、重新启动 Mail 不会清除此标记；本应用本次运行内保持关闭，直到点击菜单栏或按 `⌥+T` 主动重新打开。
- **跟随选中邮件**（默认开启）：独立于自动显示，手动打开 HUD 后仍可跟随邮件切换。首次显示会同步一次；关闭跟随后，自动收起再显示保留当前译文，主动重新打开或快捷键仍会同步当前选择一次；没有阅读窗口时，手动打开仍可显示操作提示。相同邮件、内容、模型配置和目标语言的同步不会打断正在进行的翻译或重翻成功/部分失败结果；强制重译请用顶部刷新。
- **设置页保护**：设置打开期间暂停自动隐藏、贴边调整及选中邮件更新；完成设置后重新评估。关闭“自动显示与收起”不会直接关闭现有浮窗，也不会主动弹窗；主动打开时仍按贴边开关执行一次定位。
- **置顶与贴边**：置顶开关实际切换正常/浮动窗口层级；自动出现不抢键盘焦点。窗口识别仅面向 Mail 的 message viewer，不把撰写窗口当作阅读窗口。

通过系统通知响应激活、隐藏和退出，并以约 **0.5～2 秒**自适应轮询兜底。Apple Events 查询在后台单任务串行执行，不会为每次 tick 堆积任务；实际同步延迟还取决于系统脚本执行时间。自动隐藏只收起窗口并保留状态，已开始的正文请求可以继续完成，不等同于取消请求。应用启动不主动启动 Mail，也不随 Mail 退出而退出自身。

原生阅读窗口识别与实际前台切换仍需实机验证；离线测试覆盖状态决策、手动关闭、设置保护、迟到结果、单任务查询、快捷键同步及窗口层级。

---

### 在线翻译性能设置

适用于 DeepSeek、OpenAI 及 Magpie 等 OpenAI 兼容自定义接口：

- **受控并发**：在 **偏好设置 → 翻译性能** 中选择并发数，默认 **2**，可选 **1～4**。若供应商严格限流或内部串行排队，降为 **1**；同一供应商配置的正文请求共享并发许可。
- **首屏优先与长文分批**：默认优先处理前两段；长邮件后续每批最多 **6 段 / 约 6,000 原文字符**。超长单段保持完整，不强行截断。每次正文请求超时 **60 秒**。
- **真实 SSE 预览**：流式模式默认“自动检测”，也可关闭或强制开启。安全解析已到达的增量 JSON，立即更新译文预览，不模拟打字或添加段间停顿。只有整批响应解码、段号和完整性校验通过后才算完成并写入成功缓存。
- **兼容与限流处理**：自动模式遇到不支持 SSE / JSON 模式的接口会有界回退，并短暂记住能力结果；强制流式不静默改为普通响应。正文遇到 **429** 遵守 `Retry-After`，并暂时降为一路；长冷却直接提示失败，不提前请求。暂时性网络错误最多重试一次，格式错误的多段批次可拆为两批重试，不无限循环。
- **保留成功段落**：其他批次失败不会清除已完成的译文；仅失败段落显示原文及错误提示。底栏“**重试失败段落**”复用成功结果；若模型配置或目标语言变更，则全量重译。顶部刷新始终强制重译当前邮件。
- **上下文段落缓存**：默认开启，使用原文、相邻上下文、目标语言、规范化接口、供应商、模型和提示词版本区分缓存，不把 API Key 写入缓存键。相同上下文的重复段落可跨邮件复用；内存 LRU 与本地磁盘缓存均有容量限制，段落缓存默认保留 30 天。清理缓存同时清理整封与段落条目，容量读数包含两者。
- **完整正文缓存与取消**：只有完整成功的正文进入整封缓存，旧半成品、预览和失败回退均不作为成功结果保存。切换邮件或重译取消旧任务，旧响应不能覆盖当前邮件。
- **按需摘要**：“AI 摘要 & 回复”页在正文完整就绪后单独请求摘要；双语对照和仅看译文不额外请求摘要。摘要失败可单独重试，不改变正文完成状态。
- **可选邻近邮件预翻译（默认关闭）**：手动开启后，仅在正文完成且不查看摘要时，以后台优先级、单路请求预翻译 Mail 当前可见列表中的随后最多两封邮件。默认每日最多 **10 封**，可调 **1～50**；预算跨启动保留，失败或取消的尝试也计数。切换邮件、重译或打开摘要页时停止。**这会读取尚未打开的邻近邮件并将正文发送给当前供应商，可能产生费用**；不生成摘要，不扫描整个邮箱，也不主动选择邮件或修改已读状态。

原生请求共用常驻 `URLSession` 连接池，HTTP 协议由系统协商。`[TranslationPerformance]` 日志记录首个预览、首个完成段落、正文耗时、缓存命中和失败数量；`[TranslationNetwork]` 记录连接复用、协议、DNS / 连接 / TLS / TTFB / 总耗时。日志不记录邮件内容、请求 URL 或 API Key；缺少某项时间时使用 `-1`。

使用下方隔离测试脚本验证离线回归，不向真实供应商发送邮件。实际 Magpie 加速幅度及原生 Mail 邻近读取仍需授权后的实机验证；首屏小批会增加长邮件请求数，并发也可能受服务端排队影响，不保证固定提升比例。以上渐进流水线适用于 HTTP 在线通道；Apple 系统翻译、AGy ACP 和演示通道保留原有展示节奏。源码改动不代表已发布安装包已同步更新。

### 安全与回归验证

- 回复操作在同一段 AppleScript 中核对 HUD 展示邮件的 ID；Mail 已切换选择时拒绝创建错误邮件的回复草稿。
- 懒摘要校验当前配置并使用当前凭据；设置变化取消失效摘要任务，迟到结果不能覆盖新状态。正文、摘要和传统 HTTP 请求共享供应商并发许可与 429 冷却。
- AGy 不再带跳过权限检查的启动参数，并拒绝 ACP 权限及其他服务端工具请求。**这不是 AGy 进程的操作系统级沙箱**；仍应使用可信的可执行程序与配置。缺段、重复标签及空译文不作为成功结果缓存。
- 邮件读取、缓存统计和清理在后台执行；隐藏或关闭 HUD 会立即停止邻近邮件预取。

在 macOS 上运行完整离线回归：

```bash
bash Scripts/test_isolated.sh
# 只验证隔离环境，不执行测试：
bash Scripts/test_isolated.sh --verify-isolation
```

脚本先验证 Foundation 的临时 home/cache 路径和外部写入限制，再正常编译测试，最后在独立沙箱中执行原生 XCTest。测试环境不继承终端中的凭据，拒绝网络、Apple Events、外部文件写入和偏好守护进程访问；不会清理当前应用的缓存。临时构建目录保留供排查。脚本依赖 macOS 的 `sandbox-exec`，不支持时直接失败，不会回退为非隔离执行。

**不建议直接在日常用户环境运行 `swift test`**：部分既有测试使用 `UserDefaults.standard` 和共享缓存服务。真实 Mail 窗口联动、在线供应商及本机 AGy 行为仍需单独授权后实测。

---

## English Overview

**MailTranslatorHUD** is a native macOS menu bar application tailored specifically for **Apple Mail.app**. It brings a seamless, floating bilingual translation interface and AI-powered summaries right beside your email window without hacking the system or disabling SIP.

### Key Highlights
- **100% Native & Sandboxed-Compliant**: Leverages Apple Events to fetch selected mail content. Completely compliant with macOS Sonoma (14.0+) and Sequoia (15.0+).
- **Magnetic Snapping**: Calculates the precise window geometry of Mail.app and snaps to its right edge using a translucent blur material (`NSVisualEffectView`).
- **Bilingual & Summary Views**: Paragraph-by-paragraph parallel translation, TL;DR summaries, key action items, and 3-tone reply suggestions.
- **One-Click Mail Reply**: Generates email reply drafts and inserts them directly into a newly opened Mail.app reply composer with a single click.
- **Flexible Engine Support**: Works with local **Google Antigravity (AGy ACP persistent process)** without API keys, DeepSeek, OpenAI, or any OpenAI-compatible custom endpoints, with a built-in zero-config Mock Mode.

---

## 🏗️ 架构与项目结构

```text
MailTranslatorHUD/
├── Package.swift                             # Swift Package Manager (macOS 14+)
├── Sources/MailTranslatorHUD/
│   ├── MainApp.swift                         # App Entry Point (@main)
│   ├── App/
│   │   └── AppDelegate.swift                 # Status Item & Global Shortcut Listeners
│   ├── Models/
│   │   ├── EmailMessage.swift                # Email, Paragraph & Status Data Models
│   │   └── AppSettings.swift                 # Persistent Config Model (Strict Concurrency Safe)
│   ├── Services/
│   │   ├── MailScriptService.swift           # AppleScript IPC with Apple Mail.app
│   │   ├── MailWatcherService.swift          # Mail.app Lifecycle & Auto-Link Watcher
│   │   ├── TranslationService.swift          # AI Translation & Lazy Summary
│   │   ├── ProgressiveTranslationPipeline.swift # First-Screen Batches & Partial Retry
│   │   ├── StreamingBatchJSON.swift           # SSE & Incremental JSON Previews
│   │   ├── ParagraphTranslationCache.swift    # Contextual Memory/Disk Cache
│   │   ├── ProviderRuntime.swift              # Capabilities & Shared Rate Limits
│   │   ├── MailPrefetchController.swift       # Optional Budgeted Background Work
│   │   ├── TranslationNetworkMetrics.swift    # Connection & Timing Diagnostics
│   │   ├── AGYACPClient.swift                # Persistent agy acp / JSON-RPC Client
│   │   └── WindowPlacementService.swift      # Magnetic Window Snapping Logic
│   ├── Window/
│   │   └── HUDWindowManager.swift            # NSPanel Lifecycle & Display Management
│   └── Views/
│       ├── HUDContentView.swift              # Main Container & State Coordinator
│       ├── EmailHeaderView.swift             # Header, Target Language Picker & Controls
│       ├── BilingualEmailView.swift          # Bilingual Paragraph View (Zero Layout Shift)
│       ├── SummaryAndReplyView.swift         # AI Summaries & Quick Reply Generator
│       └── SettingsView.swift                # Preference Panel (API Key & Endpoints)
├── Resources/
│   └── Info.plist                            # Bundle Identifier & LSUIElement=YES
└── Scripts/
    ├── build_app.sh                          # One-Click Build & CodeSign Script
    └── package_release.sh                    # Release DMG & Zip Packaging Script
```

---

## 📄 开源许可证

本项目基于 [MIT 许可证](LICENSE) 开源。欢迎提交 Issue 与 Pull Request！
