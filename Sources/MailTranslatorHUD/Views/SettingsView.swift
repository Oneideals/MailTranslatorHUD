import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var testStatus: String? = nil
    @State private var isTesting: Bool = false
    @State private var cacheUsageText: String = "正在计算缓存..."
    @State private var isClearingCache: Bool = false
    @State private var clearSuccess: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 标题
            HStack {
                Label("偏好设置", systemImage: "gearshape.fill")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }

            Divider()

            Form {
                Section("AI 翻译引擎配置") {
                    Picker("服务提供商", selection: $settings.provider) {
                        ForEach(selectableProviders) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }
                    .onChange(of: settings.provider) { oldValue, newValue in
                        // 必须把 oldValue 传进去：Picker 的绑定会**先**把新值写进 @AppStorage，
                        // `.onChange` 才回调 —— 回调里 `settings.provider` 已经是新的那一个，
                        // 拿它当「离开的 provider」会把归档记错（切到系统翻译时甚至什么都不记）。
                        settings.resetToDefaults(for: newValue, from: oldValue)
                    }

                    if settings.provider == .agyCLI {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                if let detected = AppSettings.detectLocalAGyPath() {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.green)
                                    Text("已检测到本地工具: \(detected)")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                } else {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(.orange)
                                    Text("未在常见目录检测到 agy，请手动填写路径")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 2)

                            TextField("AGy 可执行文件路径 (留空使用自动检测):", text: $settings.agyPath)
                                .textFieldStyle(.roundedBorder)

                            HStack {
                                TextField("模型名称 (Model):", text: $settings.modelName)
                                    .textFieldStyle(.roundedBorder)

                                Menu("常用模型") {
                                    Button("gemini-3.8-flash-high (极速·推荐)") {
                                        settings.modelName = "gemini-3.8-flash-high"
                                    }
                                    Button("gemini-3.7-flash-high") {
                                        settings.modelName = "gemini-3.7-flash-high"
                                    }
                                    Button("gemini-3.1-pro-high (深度推理)") {
                                        settings.modelName = "gemini-3.1-pro-high"
                                    }
                                    Button("claude-sonnet-4-6") {
                                        settings.modelName = "claude-sonnet-4-6"
                                    }
                                    Button("claude-opus-4-6-thinking") {
                                        settings.modelName = "claude-opus-4-6-thinking"
                                    }
                                }
                            }

                            Text("💡 经由本机 Google Antigravity CLI 驱动，免配置 API Key，完全继承本地已登录会话。")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                    } else if settings.provider.requiresAPIKey {
                        TextField("API 端点 (Base URL):", text: $settings.apiEndpoint)
                            .textFieldStyle(.roundedBorder)

                        SecureField("API Key:", text: $settings.apiKey)
                            .textFieldStyle(.roundedBorder)

                        TextField("模型名称 (Model):", text: $settings.modelName)
                            .textFieldStyle(.roundedBorder)
                    } else if settings.provider == .appleSystem {
                        Text("💡 由 macOS 内置翻译在设备上离线完成，无需 API Key。若目标语言包未安装，系统会提示下载。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    } else {
                        Text("💡 演示模式内置模拟翻译与要点提取，无需任何网络请求或 API Key。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }

                Section("默认目标语言") {
                    Picker("译文语言:", selection: $settings.targetLanguage) {
                        ForEach(TargetLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                }

                Section("窗口交互选项") {
                    Toggle("随「邮件」应用联动启闭", isOn: $settings.autoLinkWithMailApp)
                    Toggle("自动贴边吸附至 Mail 窗口", isOn: $settings.autoSnapToMailWindow)
                    Toggle("悬浮窗保持最前 (Always on Top)", isOn: $settings.keepWindowOnTop)

                    if settings.autoLinkWithMailApp {
                        Text("💡 打开或切换至「邮件」应用时浮窗自动弹出并吸附；退出或关闭邮件窗口时浮窗自动收起。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }

                Section("本地存储与缓存") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("翻译持久化缓存")
                                    .font(.system(size: 12, weight: .medium))
                                Text(cacheUsageText)
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            Button(action: clearCache) {
                                if isClearingCache {
                                    ProgressView().controlSize(.small)
                                } else {
                                    HStack(spacing: 4) {
                                        if clearSuccess {
                                            Image(systemName: "checkmark")
                                                .foregroundColor(.green)
                                        }
                                        Text(clearSuccess ? "已清理" : "清除缓存")
                                    }
                                }
                            }
                            .disabled(isClearingCache)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Text("💡 已翻译的邮件保存在本机 ~/Library/Caches，二次点击 0ms 秒开且不消耗 API Token。只有点击右上角「刷新」才会重新翻译并覆盖。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }

                Section("快捷键") {
                    HStack {
                        Text("触发翻译:")
                        Spacer()
                        Text("⌥ + T (Option + T)")
                            .font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15)))
                    }
                }
            }

            if let testStatus = testStatus {
                Text(testStatus)
                    .font(.system(size: 11))
                    .foregroundColor(testStatus.contains("成功") ? .green : .red)
            }

            HStack {
                if settings.provider == .agyCLI {
                    Button(action: testConnection) {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("测试 AGy CLI 连通性")
                        }
                    }
                    .disabled(isTesting)
                } else if settings.provider.requiresAPIKey {
                    Button(action: testConnection) {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("测试 API 连接")
                        }
                    }
                    .disabled(isTesting || settings.apiKey.isEmpty)
                }

                Spacer()
            }
        }
        .padding(18)
        .frame(width: 470, height: 540)
        .onAppear {
            updateCacheUsage()
        }
    }

    /// 设置页可选的 provider
    ///
    /// 系统翻译只从 macOS 26 起对本产品开放（P0 计划的产品门槛）：旧系统上选中它只会静默回退到
    /// LLM，不如直接不列。但如果设置里已经存着 `.appleSystem`（降级安装 / 迁移过来的偏好），
    /// 仍把它留在列表里 —— 否则 Picker 选不中当前值，会显示成空白。
    private var selectableProviders: [TranslationProvider] {
        guard #available(macOS 26.0, *) else {
            let showsAppleSystem = settings.provider == .appleSystem
            return TranslationProvider.allCases.filter { $0 != .appleSystem || showsAppleSystem }
        }
        return TranslationProvider.allCases
    }

    private func updateCacheUsage() {
        Task {
            let usage = MailCacheService.shared.formattedDiskUsage()
            await MainActor.run {
                self.cacheUsageText = usage
            }
        }
    }

    private func clearCache() {
        isClearingCache = true
        Task {
            MailCacheService.shared.clearAll()
            try? await Task.sleep(nanoseconds: 300_000_000)
            await MainActor.run {
                self.isClearingCache = false
                self.clearSuccess = true
                self.cacheUsageText = "已缓存 0 封邮件 · 0 KB"
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await MainActor.run {
                self.clearSuccess = false
                self.updateCacheUsage()
            }
        }
    }

    private func testConnection() {
        isTesting = true
        testStatus = "正在测试连接..."
        let config = settings.toConfig()
        let targetLang = settings.targetLanguage

        Task {
            let dummyMessage = EmailMessage(
                subject: "Test Subject",
                sender: "test@example.com",
                date: "Today",
                rawContent: "Hello world, this is a test email message.",
                paragraphs: [EmailParagraph(original: "Hello world, this is a test email message.")]
            )
            do {
                _ = try await TranslationService.shared.translateEmail(
                    message: dummyMessage,
                    targetLang: targetLang,
                    config: config
                )
                await MainActor.run {
                    testStatus = "✅ 连接成功！API 返回正常"
                    isTesting = false
                }
            } catch {
                await MainActor.run {
                    testStatus = "❌ 连接失败: \(error.localizedDescription)"
                    isTesting = false
                }
            }
        }
    }
}
