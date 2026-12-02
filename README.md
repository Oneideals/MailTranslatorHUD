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
- 🔄 **随「邮件」应用联动启闭**：打开或切换至 Apple Mail 时浮窗自动弹出并吸附；退出「邮件」或关闭所有邮件窗口时浮窗自动收起，真正无感伴随。
- 🧲 **智能贴边磁吸**：高度自适应贴合 Mail 窗口，随 Mail 窗口移动贴合，右侧空间不足自动智能停靠左侧。
- 📑 **三种呈现视图**：
  - **逐段双语对照**：原文与译文段落级排版，右上角 Overlay 复制按钮平滑淡入淡出；
  - **仅看译文**：沉浸式阅读译文，支持一键复制整篇译文；
  - **AI 摘要 & 快捷回复**：要旨提炼 + 待办清单 + 3 种语气一键调起回信。
- 🌐 **灵活的多模型支持**：
  - 支持 **Google Antigravity (本地 AGy ACP)**：复用一个常驻的 `agy acp` 进程（JSON-RPC over NDJSON），免 API Key、零额外配置，驱动本机可用的 Gemini 4 Hydrogen 系列模型；
  - 支持 **DeepSeek**（高性价比推荐）、**OpenAI (GPT-4o / GPT-4o-mini)**、任何兼容 OpenAI 的自定义端点（支持深度推理/长文本模型）；
  - 内置 **离线演示模式 (Mock Engine)**，无需 API Key 也能开箱体验完整闭环。
- ⏱️ **长邮件与思考模型优化**：内置 180s 宽裕超时配置、实时耗时计数与段落聚合算法。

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
│   │   ├── TranslationService.swift          # AI Translation & Prompt Pipeline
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
