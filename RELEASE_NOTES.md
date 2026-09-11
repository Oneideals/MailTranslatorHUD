## 📬 MailTranslatorHUD v1.0.0 正式发布！

专为 **macOS 自带“邮件”（Apple Mail.app）** 打造的原生、轻量、沉浸式双语翻译与 AI 辅助沟通工具。

---

### ✨ 核心特性

- ⚡️ **快捷呼出 (⌥ + T / Option + T)**：在 Mail 中点击任意邮件，一键自动提取并翻译；
- 🧲 **智能贴边磁吸 (Magnetic Snapping)**：高度自适应贴合 Mail 窗口，随 Mail 窗口移动贴合，右侧空间不足自动智能停靠左侧；
- 📑 **三种呈现视图**：
  - **逐段双语对照**：原文与译文段落级垂直对照，右上角悬浮层复制，彻底杜绝文字折行抖动（Zero Layout Shift）；
  - **仅看译文**：沉浸式阅读译文，支持一键复制整篇全文译文；
  - **AI 摘要 & 快捷回复**：核心要旨直击 + 待办要点清单 + 3 种不同语气（积极/委婉/澄清）回复草稿；
- ✉️ **一键原生回信**：点击草稿旁「在 Mail 中回复」，自动在 Apple Mail 中打开回复窗口并填入草稿；
- 🌐 **多模型与离线演示**：支持 DeepSeek（高性价比推荐）、OpenAI、任意兼容端点；内置零门槛开箱即用的离线演示引擎。

---

### 📦 下载与安装

1. 下载下方 Assets 中的 **`MailTranslatorHUD-v1.0.0.dmg`**；
2. 双击打开磁盘镜像，将 **`MailTranslatorHUD.app`** 拖入 **`Applications`** 文件夹；
3. 打开应用后，图标将常驻在顶部菜单栏；
4. 首次打开如遇 macOS 安全提示，请在终端执行：
   ```bash
   xattr -cr /Applications/MailTranslatorHUD.app
   ```

---

### 🔐 SHA256 校验和

- `MailTranslatorHUD-v1.0.0.dmg`: `8bc3585e46fda429ec09c3b397789043f5743cb33470a8e84253583833dba76e`
- `MailTranslatorHUD-v1.0.0.zip`: `233f6f3f9c3b68ac7b98802dd6fa8e4089ac6c50317f96f83f130965f0d6abee`
