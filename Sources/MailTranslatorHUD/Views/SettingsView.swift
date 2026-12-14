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
                                        .fixedSize(horizontal: false, vertical: true)
                                } else {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(.orange)
                                    Text("未在常见目录检测到 agy，请手动填写路径")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.vertical, 2)

                            TextField("AGy 可执行文件路径 (留空使用自动检测):", text: $settings.agyPath)
                                .textFieldStyle(.roundedBorder)

                            HStack {
                                TextField("模型名称 (Model):", text: $settings.modelName)
                                    .textFieldStyle(.roundedBorder)

                                Menu("常用模型") {
                                    Button("gemini-4-hydrogen-high (默认·推荐)") {
                                        settings.modelName = "gemini-4-hydrogen-high"
                                    }
                                    Button("gemini-4-hydrogen-xhigh (深度推理)") {
                                        settings.modelName = "gemini-4-hydrogen-xhigh"
                                    }
                                    Button("gemini-4-hydrogen-medium") {
                                        settings.modelName = "gemini-4-hydrogen-medium"
                                    }
                                    Button("gemini-4-hydrogen-low (极速)") {
                                        settings.modelName = "gemini-4-hydrogen-low"
                                    }
                                }
                            }

                            Text("💡 经由本机 Google Antigravity ACP 常驻进程驱动，免配置 API Key，完全继承本地已登录会话。")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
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
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("💡 演示模式内置模拟翻译与要点提取，无需任何网络请求或 API Key。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if settings.provider.requiresAPIKey || settings.provider == .appleSystem {
                    Section("翻译性能") {
                        Picker("最大并发请求", selection: $settings.maxConcurrentRequests) {
                            Text("1（适合严格限流接口）").tag(1)
                            Text("2（默认）").tag(2)
                            Text("3").tag(3)
                            Text("4").tag(4)
                        }
                        Picker("流式输出", selection: $settings.streamingMode) {
                            ForEach(TranslationStreamingMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                        }
                        Toggle("首屏优先（前 2 段独立请求）", isOn: $settings.prioritizeFirstScreen)
                        Toggle("复用已翻译段落", isOn: $settings.useParagraphCache)
                        Toggle("后台预翻译相邻邮件", isOn: $settings.prefetchNearbyMail)
                            .disabled(!settings.provider.requiresAPIKey)
                        if settings.prefetchNearbyMail {
                            Stepper("每日最多预翻译 \(settings.prefetchDailyLimit) 封", value: $settings.prefetchDailyLimit, in: 1...50)
                        }
                        Text("后台预翻译默认关闭。开启后会读取当前可见列表中后续最多 2 封尚未打开的邮件，并将正文发送给所选供应商，可能产生费用；仅在当前正文就绪后运行，切换邮件即取消。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("自动检测 SSE / JSON 模式，不兼容时回退；遇到 429 按 Retry-After 等待并暂时降为一路。每批仍最多 6 段；失败批次独立重试，不重翻成功段落。系统翻译回退在线接口时使用并发、流式与段落缓存设置；后台预翻译仅在直接选择在线供应商时生效。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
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
                    Toggle("自动显示与收起", isOn: $settings.autoLinkWithMailApp)
                    Picker("显示模式", selection: $settings.hudLinkageMode) {
                        ForEach(HUDLinkageMode.allCases) { mode in Text(mode.displayName).tag(mode) }
                    }
                    Toggle("跟随选中邮件", isOn: $settings.followSelectedMail)
                    Toggle("自动贴边吸附至 Mail 阅读窗口", isOn: $settings.autoSnapToMailWindow)
                    Toggle("悬浮窗保持最前 (Always on Top)", isOn: $settings.keepWindowOnTop)
                        .onChange(of: settings.keepWindowOnTop) { _, _ in HUDWindowManager.shared.applyWindowPreferences() }

                    if settings.autoLinkWithMailApp {
                        Text("💡 阅读伴随：Mail 在前台或正在操作浮窗时显示，切到其他应用时收起；固定显示：阅读窗口可用时保留浮窗。撰写、最小化和隐藏窗口不触发自动显示。手动关闭后保持关闭，菜单栏或 ⌥+T 可重新打开并同步当前邮件。设置打开时暂停自动隐藏、贴边和选中邮件更新。")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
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
                                    .fixedSize(horizontal: false, vertical: true)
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
                            .fixedSize(horizontal: false, vertical: true)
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
            // macOS 默认列式 Form 不滚动；分组样式内置滚动，标题和连接测试区保持在外。
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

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
                            Text("测试 AGy ACP 连通性")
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
            let usage = await Task.detached(priority: .utility) {
                MailCacheService.shared.formattedDiskUsage()
            }.value
            await MainActor.run {
                self.cacheUsageText = usage
            }
        }
    }

    private func clearCache() {
        isClearingCache = true
        Task {
            await Task.detached(priority: .utility) { MailCacheService.shared.clearAll() }.value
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

        Task {
            do {
                // Body translation deliberately degrades failures to a visible original-text result.
                // A connection test must instead propagate authentication/network errors, skip caches
                // and never report a mock fallback as successful authentication.
                if config.provider.requiresAPIKey {
                    _ = try await LLMClient(config: config).chat(
                        messages: [ChatMessage(role: "user", content: "Reply with OK.")],
                        responseFormatJSON: false, timeout: 30
                    )
                } else if config.provider == .agyCLI {
                    _ = try await TranslationService.shared.executeAGyCommand(
                        prompt: "Reply with OK. Do not use any tools.", model: config.modelName,
                        customExecutable: config.agyPath
                    )
                } else {
                    throw LLMError.emptyContent
                }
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
