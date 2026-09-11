# MailTranslatorHUD (邮件翻译悬浮助手)

专为 **macOS 自带邮件应用（Apple Mail.app）** 打造的原生、轻量、沉浸式双语翻译与沟通辅助工具。

采用 **SwiftUI + AppleScript 自动化 + 磁吸贴边 HUD** 架构，无需侵入 Mail.app 进程，不改动原始邮件内容，完美适配 macOS Sonoma (14.0+) 与 macOS Sequoia (15.0+)。

---

## ✨ 核心特性

1. **一键提取与翻译 (⌥ + T / Option + T)**
   - 在 Mail.app 中阅读任意邮件时，按下快捷键或点击菜单栏图标，自动提取邮件主题、发件人、日期与完整正文。
2. **智能贴边磁吸 HUD (Magnetic Snapping)**
   - 悬浮窗自动计算 Mail.app 窗口坐标与屏幕可用区域，无缝贴合在邮件窗口右侧（若屏幕空间不足则自动停靠左侧或自适应）。
   - 采用 macOS 原生磨砂毛玻璃半透明材质（Material Blur），具备非抢焦点与窗口置顶特性。
3. **三种呈现视图模式**
   - **双语对照**：原文与译文逐段垂直排版对照，支持鼠标悬停一键复制单句译文；
   - **仅看译文**：沉浸式阅读译文，支持一键复制整篇全文译文；
   - **AI 摘要 & 快捷回复**：
     - **一句话核心要旨**：快速掌握邮件主要目的与结论；
     - **关键行动要点 (Action Items)**：自动提取截止时间与待办事项；
     - **3 种预置语气回复草稿**（积极接受 / 委婉推迟 / 索取细节），不仅支持一键复制，还支持**直接在 Mail 中打开并自动填入回复草稿**。
4. **多语言与灵活的模型支持**
   - 支持简体中文、英语、日语、韩语、法语、德语、西班牙语等一键切换；
   - 支持 **DeepSeek**（高性价比推荐）、**OpenAI (GPT-4o / GPT-4o-mini)**、任何兼容 OpenAI 的第三方模型 API；
   - **内置离线演示模式 (Mock Engine)**：无需配置 API Key 即可快速体验全套流程。

---

## 🛠️ 项目结构

```
MailTranslatorHUD/
├── Package.swift                    # Swift Package Manager 配置 (macOS v14+)
├── Sources/MailTranslatorHUD/
│   ├── MainApp.swift                # 应用入口 (@main)
│   ├── App/
│   │   └── AppDelegate.swift        # 状态栏图标 (NSStatusItem) 与全局快捷键监听
│   ├── Models/
│   │   ├── EmailMessage.swift       # 邮件、段落、回复建议与翻译状态数据模型
│   │   └── AppSettings.swift        # 用户偏好设置模型 (@AppStorage / Sendable)
│   ├── Services/
│   │   ├── MailScriptService.swift  # AppleScript 提取邮件与调起回复的核心通信服务
│   │   ├── TranslationService.swift # AI 翻译引擎协议与请求封装
│   │   └── WindowPlacementService.swift # 智能贴边坐标计算算法
│   ├── Window/
│   │   └── HUDWindowManager.swift   # NSPanel 悬浮窗管理与生命周期控制
│   └── Views/
│       ├── HUDContentView.swift     # 核心悬浮面板主视图
│       ├── EmailHeaderView.swift    # 顶部邮件头与操作栏
│       ├── BilingualEmailView.swift # 逐段双语对照与译文渲染视图
│       ├── SummaryAndReplyView.swift# 核心速览、行动要点与智能回复建议
│       └── SettingsView.swift       # 偏好设置面板
├── Resources/
│   └── Info.plist                   # 权限声明与 LSUIElement=YES 纯后台配置
└── Scripts/
    └── build_app.sh                 # 一键 Release 编译并生成 .app 脚本
```

---

## 🚀 编译与运行

### 1. 一键构建 App Bundle
在终端运行：
```bash
./Scripts/build_app.sh
```
执行后将在项目根目录生成 `MailTranslatorHUD.app`。

### 2. 启动应用
- 直接双击生成的 `MailTranslatorHUD.app`；
- 或在终端执行：
  ```bash
  open MailTranslatorHUD.app
  ```

首次运行时，macOS 会弹出权限提示：“**MailTranslatorHUD 想要控制“邮件”**”，点击“**允许**”即可。

---

## ⌨️ 快捷操作指引

- **⌥ + T (Option + T)**：触发翻译当前 Mail 中选中的邮件（并贴边弹出 HUD）；
- **点击顶部状态栏图标**：快速切换显示/隐藏悬浮窗；
- **右键状态栏图标**：打开主菜单（设置、关于、退出）；
- **面板右上角 ⚙️**：打开偏好设置，配置自己的 DeepSeek / OpenAI API Key。
