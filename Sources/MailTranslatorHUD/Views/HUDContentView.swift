import SwiftUI

@MainActor
public final class HUDViewModel: ObservableObject {
    @Published public var email: EmailMessage? = nil
    @Published public var status: TranslationStatus = .idle
    @Published public var displayMode: ViewDisplayMode = .bilingual
    @Published public var showingSettings: Bool = false
    @Published public var currentTranslatingIndex: Int = 0
    @Published public var totalParagraphsCount: Int = 0
    /// 实际引擎与用户所选不一致时的一句话（如「系统翻译不可用，已回退到 DeepSeek」）
    @Published public var effectiveEngineNotice: String? = nil
    /// 这一封是不是被整封降级回了原文（`TranslationOutcome.degradedToOriginal`）
    ///
    /// 与上一个字段分工不同：`effectiveEngineNotice` 是「本该离线却用了在线」那类提醒，
    /// 本字段是「根本没有译文」。读数行靠它分辨「翻译就绪」与「翻译失败，已显示原文」——
    /// 两者都是 `.success`，对用户却是完全相反的事。
    @Published public var isDegradedResult: Bool = false

    private var currentTranslationTask: Task<Void, Never>? = nil

    public init() {}

    public var statusIndicatorColor: Color {
        // 降级不能亮绿灯：整封一个字都没翻，绿色圆点会把它读成成功。
        // 用橙色而不是红色：翻译没崩，只是没成功，用户该做的是重试。
        if isDegradedResult, status == .success { return .orange }
        switch status {
        case .idle: return .secondary
        case .waitingForSelection: return .blue
        case .loadingMail, .translating: return .orange
        case .success: return .green
        case .error: return .red
        }
    }

    /// 左下角极简读数文案
    public var statusReadingText: String {
        switch status {
        case .idle:
            return "就绪"
        case .waitingForSelection:
            return "请在 Apple Mail 中选择一封邮件"
        case .loadingMail:
            return "正在读取邮件内容..."
        case .translating:
            if totalParagraphsCount > 0 {
                let pct = min(99, max(5, Int((Double(currentTranslatingIndex) / Double(totalParagraphsCount)) * 100)))
                return "正在翻译第 \(currentTranslatingIndex)/\(totalParagraphsCount) 段 (\(pct)%)"
            } else {
                return "正在连接翻译引擎..."
            }
        case .success:
            // 整封降级时不能说「翻译就绪」：那是把一次失败读成成功，用户再也不会去点重试。
            // 这句话本身就是重试入口的指路牌（「点击重新翻译」）。
            if isDegradedResult, let notice = effectiveEngineNotice {
                let count = email?.paragraphs.count ?? totalParagraphsCount
                return count > 0 ? "\(notice) (共 \(count) 段)" : notice
            }
            if let mail = email, TranslationService.isChineseText(mail.rawContent) {
                let count = mail.paragraphs.count
                return count > 0 ? "当前邮件为中文，无需翻译 (共 \(count) 段)" : "当前邮件为中文，无需翻译"
            }
            let count = email?.paragraphs.count ?? totalParagraphsCount
            let base = count > 0 ? "全部 \(count) 段翻译就绪 (100%)" : "翻译就绪"
            // 用户选了离线翻译却实际在用大模型时必须说一声：否则「已就绪」会盖住一次静默降级
            if let notice = effectiveEngineNotice {
                return "\(base) · \(notice)"
            }
            return base
        case .error(let msg):
            return "错误: \(msg)"
        }
    }

    /// 当前前台聚焦展示的邮件唯一 Session 令牌（每一次用户切换邮件，该 Token 立即更新）
    private var activeSessionId: UUID = UUID()
    /// 当前前台所聚焦展示的邮件真实 ID
    private var activeMailId: String? = nil

    /// 缓存键：一律按「实际产出译文的引擎」拼
    ///
    /// `effective` 由服务在分派 / 回退时发布；还没发布时它就是 provider 指纹（即前置拦截用的那一格）。
    /// 集中在一处，是为了让缓存写入永远与「到底谁译的」对齐，而不是与「用户选了什么」对齐。
    private func cacheKey(
        forMail mailId: String,
        content: String,
        targetLang: TargetLanguage,
        effective: EffectiveEngineSlot
    ) -> String {
        MailCacheService.makeCacheKey(
            mailId: mailId,
            content: content,
            targetLang: targetLang,
            fingerprint: effective.cacheFingerprint
        )
    }

    /// 只有「这一封真的拿到了译文」才允许写缓存
    ///
    /// 降级（整封回退原文）时 `translated` 与 `original` 逐字节相同：写进缓存，用户重开这封邮件
    /// 就是 0ms 命中，翻译永远不会再发生，而界面还会写着「翻译就绪」。
    /// 服务侧的写入已经按同一条件挡住了，这里是另一半 —— HUD 在回调里自己写的那几处。
    private func writeCache(
        message: EmailMessage,
        mailId: String,
        content: String,
        targetLang: TargetLanguage,
        effective: EffectiveEngineSlot
    ) {
        guard !effective.isDegraded else { return }
        MailCacheService.shared.set(
            key: cacheKey(forMail: mailId, content: content, targetLang: targetLang, effective: effective),
            message: message,
            targetLang: targetLang
        )
    }

    public func triggerTranslation(settings: AppSettings) {
        let sessionToken = UUID()
        self.activeSessionId = sessionToken

        currentTranslationTask?.cancel()
        status = .loadingMail
        currentTranslatingIndex = 0
        totalParagraphsCount = 0

        let config = settings.toConfig()
        let targetLang = settings.targetLanguage
        let fingerprint = TranslationFingerprint(config: config)
        // HUD 的每一次缓存写入都读「实际产出译文的引擎」指纹：服务在分派 / 回退时发布，
        // 落不到 provider 那一格（否则一次失败的系统翻译会把未翻译的原文锁进系统翻译的缓存槽）
        let effective = EffectiveEngineSlot(providerFingerprint: fingerprint)
        effectiveEngineNotice = nil
        isDegradedResult = false
        currentTranslationTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let rawData = try MailScriptService.shared.fetchSelectedMail()

                // 若在获取邮件期间用户已切换到其他邮件，立即中止前台渲染
                guard self.activeSessionId == sessionToken else { return }

                self.activeMailId = rawData.id

                // 🎯 核心优化 1：前置拦截！若此邮件已经翻译过并存在缓存，直接 0ms 秒开呈现，不进入翻译中骨架屏与读数
                let cacheKey = MailCacheService.makeCacheKey(mailId: rawData.id, content: rawData.content, targetLang: targetLang, fingerprint: fingerprint)
                if let cached = MailCacheService.shared.get(key: cacheKey) {
                    self.email = cached
                    self.totalParagraphsCount = cached.paragraphs.count
                    self.currentTranslatingIndex = cached.paragraphs.count
                    self.status = .success
                    return
                }

                // 🎯 核心优化 2：中文邮件智能识别与免翻译直出！
                // 当目标语言为中文（zhHans）且邮件原文为中文时，无需翻译，直接 0ms 原文秒开，零网络开销与零 Token 消耗
                if targetLang == .zhHans && TranslationService.isChineseText(rawData.content) {
                    let paras = TranslationService.shared.splitIntoParagraphs(text: rawData.content)
                    let chineseParas = paras.map { p in
                        var cp = p
                        cp.isLoading = false
                        cp.translated = p.original
                        return cp
                    }
                    let chineseMail = EmailMessage(
                        id: rawData.id,
                        subject: rawData.subject,
                        sender: rawData.sender,
                        date: rawData.date,
                        rawContent: rawData.content,
                        paragraphs: chineseParas,
                        summary: "当前邮件为中文原文，无需翻译。",
                        actionItems: [],
                        replySuggestions: [],
                        isSummaryLoading: false
                    )
                    self.email = chineseMail
                    self.totalParagraphsCount = chineseParas.count
                    self.currentTranslatingIndex = chineseParas.count
                    self.status = .success
                    MailCacheService.shared.set(key: cacheKey, message: chineseMail, targetLang: targetLang)
                    return
                }

                var paragraphs = TranslationService.shared.splitIntoParagraphs(text: rawData.content)
                for i in 0..<paragraphs.count {
                    paragraphs[i].isLoading = true
                }

                var workingMail = EmailMessage(
                    id: rawData.id,
                    subject: rawData.subject,
                    sender: rawData.sender,
                    date: rawData.date,
                    rawContent: rawData.content,
                    paragraphs: paragraphs,
                    isSummaryLoading: true
                )

                // 立即秒显原文与发件人，消除等待！
                self.email = workingMail
                self.totalParagraphsCount = paragraphs.count
                self.currentTranslatingIndex = 1
                self.status = .translating(progress: 0.05)

                let finalResult = try await TranslationService.shared.translateEmailSegmentStreaming(
                    message: workingMail,
                    targetLang: targetLang,
                    config: config,
                    onParagraphChunk: { [weak self] index, chunk in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            if index < workingMail.paragraphs.count {
                                let prev = workingMail.paragraphs[index].translated ?? ""
                                workingMail.paragraphs[index].translated = prev + chunk
                                workingMail.paragraphs[index].isLoading = true
                            }

                            // 严格隔离：仅当前台仍停留在此邮件时才驱动 UI 刷新，杜绝横跳！
                            if self.activeSessionId == sessionToken && self.activeMailId == rawData.id {
                                if var cur = self.email, index < cur.paragraphs.count {
                                    cur.paragraphs[index].translated = workingMail.paragraphs[index].translated
                                    cur.paragraphs[index].isLoading = true
                                    self.email = cur
                                } else {
                                    self.email = workingMail
                                }
                            }
                        }
                    },
                    onParagraphComplete: { [weak self] index, fullText in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            if index < workingMail.paragraphs.count {
                                workingMail.paragraphs[index].translated = fullText
                                workingMail.paragraphs[index].isLoading = false
                            }

                            // 核心收益：后台即使被切走也静默写回缓存，等用户切回瞬间秒开！
                            // 键必须用实际引擎指纹：系统翻译失败时这一封一个字都没译，
                            // 写进系统翻译那一格会让前端拦截永远命中这份未翻译文本。
                            // 降级（整封回退原文）时 `writeCache` 会直接拒写：那种「译文」就是原文。
                            self.writeCache(
                                message: workingMail,
                                mailId: rawData.id,
                                content: rawData.content,
                                targetLang: targetLang,
                                effective: effective
                            )

                            if self.activeSessionId == sessionToken && self.activeMailId == rawData.id {
                                if var cur = self.email, index < cur.paragraphs.count {
                                    cur.paragraphs[index].translated = fullText
                                    cur.paragraphs[index].isLoading = false
                                    self.email = cur
                                } else {
                                    self.email = workingMail
                                }
                            }
                        }
                    },
                    onProgressUpdate: { [weak self] current, total in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            if self.activeSessionId == sessionToken && self.activeMailId == rawData.id {
                                self.currentTranslatingIndex = current
                                self.totalParagraphsCount = total
                                let pct = total > 0 ? Double(current) / Double(total) : 1.0
                                self.status = .translating(progress: min(0.99, max(0.05, pct)))
                            }
                        }
                    },
                    onSummaryUpdate: { [weak self] summary, actions, suggestions in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            workingMail.summary = summary
                            workingMail.actionItems = actions
                            workingMail.replySuggestions = suggestions
                            workingMail.isSummaryLoading = false

                            self.writeCache(
                                message: workingMail,
                                mailId: rawData.id,
                                content: rawData.content,
                                targetLang: targetLang,
                                effective: effective
                            )

                            if self.activeSessionId == sessionToken && self.activeMailId == rawData.id {
                                self.email = workingMail
                            }
                        }
                    },
                    onEffectiveEngine: { effectiveEngine in
                        // 服务在分派 / 回退时发布「这次真正用了谁」：先写进槽，再刷新一句提示
                        effective.publish(effectiveEngine)
                        let notice = TranslationService.engineNotice(
                            provider: config.provider,
                            engine: effectiveEngine.engine,
                            fallbackProvider: config.llmFallback?.provider
                        )
                        Task { @MainActor [weak self] in
                            self?.effectiveEngineNotice = notice
                        }
                    },
                    onOutcome: { outcome in
                        // 降级不是「内部小插曲」：先记进槽位（缓存写入要看它），再把那句话摆到读数行。
                        // 顺序反过来就会漏掉最先那几段 —— 逐段回调紧跟在这之后。
                        effective.publishOutcome(outcome)
                        guard let notice = outcome.notice else { return }
                        Task { @MainActor [weak self] in
                            self?.effectiveEngineNotice = notice
                            self?.isDegradedResult = true
                        }
                    }
                )

                // 同一条规矩落到最后一次写入：降级结果整体不落缓存
                self.writeCache(
                    message: finalResult,
                    mailId: rawData.id,
                    content: rawData.content,
                    targetLang: targetLang,
                    effective: effective
                )

                if self.activeSessionId == sessionToken && self.activeMailId == rawData.id {
                    self.email = finalResult
                    self.status = .success
                }
            } catch is CancellationError {
                // 保持静默
            } catch MailScriptError.noSelection {
                if self.activeSessionId == sessionToken {
                    self.email = nil
                    self.status = .waitingForSelection
                }
            } catch {
                if self.activeSessionId == sessionToken {
                    self.status = .error(error.localizedDescription)
                }
            }
        }
    }

    public func retranslateCurrentMail(settings: AppSettings) {
        guard var current = email else { return }
        let sessionToken = UUID()
        self.activeSessionId = sessionToken

        currentTranslationTask?.cancel()

        for i in 0..<current.paragraphs.count {
            current.paragraphs[i].isLoading = true
            current.paragraphs[i].translated = nil
        }
        current.isSummaryLoading = true
        self.email = current
        self.totalParagraphsCount = current.paragraphs.count
        self.currentTranslatingIndex = 1
        self.status = .translating(progress: 0.05)

        let config = settings.toConfig()
        let fingerprint = TranslationFingerprint(config: config)
        let targetLang = settings.targetLanguage
        let targetMailId = current.id
        let targetContent = current.rawContent
        // 与首次翻译同一套：缓存写入按实际引擎指纹，不按 provider
        let effective = EffectiveEngineSlot(providerFingerprint: fingerprint)
        effectiveEngineNotice = nil
        isDegradedResult = false

        // 🎯 核心交互：用户点击「重新翻译/刷新」，强制废弃旧缓存，重新触发大模型翻译并覆盖
        let cacheKey = MailCacheService.makeCacheKey(mailId: targetMailId, content: targetContent, targetLang: targetLang, fingerprint: fingerprint)
        MailCacheService.shared.delete(key: cacheKey)

        // 若当前邮件为中文且目标语言为中文，刷新时重点提炼 AI 摘要与回复建议（无需重复翻译中文到中文）
        if targetLang == .zhHans && TranslationService.isChineseText(targetContent) {
            for i in 0..<current.paragraphs.count {
                current.paragraphs[i].isLoading = false
                current.paragraphs[i].translated = current.paragraphs[i].original
            }
            current.isSummaryLoading = true
            self.email = current
            self.status = .translating(progress: 0.5)

            currentTranslationTask = Task { [weak self] in
                guard let self = self else { return }
                do {
                    let (summary, actions, suggestions) = try await TranslationService.shared.requestSummaryAndSuggestions(
                        message: current,
                        targetLang: targetLang,
                        config: config
                    )
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        if self.activeSessionId == sessionToken && self.activeMailId == targetMailId {
                            var updated = current
                            updated.summary = summary ?? "当前邮件为中文原文，无需翻译。"
                            updated.actionItems = actions
                            updated.replySuggestions = suggestions
                            updated.isSummaryLoading = false
                            self.email = updated
                            self.status = .success
                            MailCacheService.shared.set(key: cacheKey, message: updated, targetLang: targetLang)
                        }
                    }
                } catch {
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        if self.activeSessionId == sessionToken && self.activeMailId == targetMailId {
                            var updated = current
                            updated.summary = "当前邮件为中文原文，无需翻译。"
                            updated.isSummaryLoading = false
                            self.email = updated
                            self.status = .success
                        }
                    }
                }
            }
            return
        }

        currentTranslationTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let finalResult = try await TranslationService.shared.translateEmailSegmentStreaming(
                    message: current,
                    targetLang: targetLang,
                    config: config,
                    // force：用户点的是「重新翻译」，不是「再看一眼」。三处缓存读都要让开，
                    // 否则上面那个 delete 白删（真正的旧译文在另一格指纹里），点击看起来没反应。
                    force: true,
                    onParagraphChunk: { [weak self] index, chunk in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            if index < current.paragraphs.count {
                                let prev = current.paragraphs[index].translated ?? ""
                                current.paragraphs[index].translated = prev + chunk
                                current.paragraphs[index].isLoading = true
                            }

                            if self.activeSessionId == sessionToken && self.activeMailId == targetMailId {
                                if var cur = self.email, index < cur.paragraphs.count {
                                    cur.paragraphs[index].translated = current.paragraphs[index].translated
                                    cur.paragraphs[index].isLoading = true
                                    self.email = cur
                                } else {
                                    self.email = current
                                }
                            }
                        }
                    },
                    onParagraphComplete: { [weak self] index, fullText in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            if index < current.paragraphs.count {
                                current.paragraphs[index].translated = fullText
                                current.paragraphs[index].isLoading = false
                            }

                            self.writeCache(
                                message: current,
                                mailId: targetMailId,
                                content: targetContent,
                                targetLang: targetLang,
                                effective: effective
                            )

                            if self.activeSessionId == sessionToken && self.activeMailId == targetMailId {
                                if var cur = self.email, index < cur.paragraphs.count {
                                    cur.paragraphs[index].translated = fullText
                                    cur.paragraphs[index].isLoading = false
                                    self.email = cur
                                } else {
                                    self.email = current
                                }
                            }
                        }
                    },
                    onProgressUpdate: { [weak self] currentIdx, total in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            if self.activeSessionId == sessionToken && self.activeMailId == targetMailId {
                                self.currentTranslatingIndex = currentIdx
                                self.totalParagraphsCount = total
                                let pct = total > 0 ? Double(currentIdx) / Double(total) : 1.0
                                self.status = .translating(progress: min(0.99, max(0.05, pct)))
                            }
                        }
                    },
                    onSummaryUpdate: { [weak self] summary, actions, suggestions in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            current.summary = summary
                            current.actionItems = actions
                            current.replySuggestions = suggestions
                            current.isSummaryLoading = false

                            self.writeCache(
                                message: current,
                                mailId: targetMailId,
                                content: targetContent,
                                targetLang: targetLang,
                                effective: effective
                            )

                            if self.activeSessionId == sessionToken && self.activeMailId == targetMailId {
                                self.email = current
                            }
                        }
                    },
                    onEffectiveEngine: { effectiveEngine in
                        effective.publish(effectiveEngine)
                        let notice = TranslationService.engineNotice(
                            provider: config.provider,
                            engine: effectiveEngine.engine,
                            fallbackProvider: config.llmFallback?.provider
                        )
                        Task { @MainActor [weak self] in
                            self?.effectiveEngineNotice = notice
                        }
                    },
                    onOutcome: { outcome in
                        effective.publishOutcome(outcome)
                        guard let notice = outcome.notice else { return }
                        Task { @MainActor [weak self] in
                            self?.effectiveEngineNotice = notice
                            self?.isDegradedResult = true
                        }
                    }
                )

                // 降级结果整体不落缓存（与首次翻译同一条规矩）
                self.writeCache(
                    message: finalResult,
                    mailId: targetMailId,
                    content: targetContent,
                    targetLang: targetLang,
                    effective: effective
                )

                if self.activeSessionId == sessionToken && self.activeMailId == targetMailId {
                    self.email = finalResult
                    self.status = .success
                }
            } catch is CancellationError {
                // 保持静默
            } catch {
                if self.activeSessionId == sessionToken {
                    self.status = .error(error.localizedDescription)
                }
            }
        }
    }
}

public struct HUDContentView: View {
    @StateObject private var settings = AppSettings.shared
    @StateObject private var viewModel = HUDViewModel()

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            // 顶部导航与邮件信息栏
            EmailHeaderView(
                email: viewModel.email,
                displayMode: $viewModel.displayMode,
                settings: settings,
                onRefresh: {
                    viewModel.triggerTranslation(settings: settings)
                },
                onClose: {
                    HUDWindowManager.shared.hide()
                }
            )

            Divider()

            // 核心内容区（邮件无论是在流式翻译还是已完成，永远直接呈现双语卡片，零遮挡）
            ZStack {
                if let _ = viewModel.email {
                    renderMainContent()
                } else {
                    switch viewModel.status {
                    case .loadingMail, .translating:
                        VStack(spacing: 12) {
                            ProgressView()
                                .controlSize(.regular)
                            Text("正在读取邮件内容...")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .waitingForSelection:
                        WaitingForSelectionView(onManualRetry: {
                            viewModel.triggerTranslation(settings: settings)
                        })
                    case .error(let message):
                        ErrorStateView(errorMessage: message, onRetry: {
                            viewModel.triggerTranslation(settings: settings)
                        })
                    case .idle, .success:
                        EmptyStateView(onTrigger: {
                            viewModel.triggerTranslation(settings: settings)
                        })
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // 底部状态栏：左下角清爽单行读数，彻底告别繁复大进度条
            HStack(spacing: 8) {
                Circle()
                    .fill(viewModel.statusIndicatorColor)
                    .frame(width: 7, height: 7)

                Text(viewModel.statusReadingText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: { viewModel.showingSettings = true }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .help("偏好设置")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
        }
        .frame(minWidth: 420, minHeight: 520)
        .background(VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow))
        .sheet(isPresented: $viewModel.showingSettings) {
            SettingsView(settings: settings)
        }
        .onAppear {
            viewModel.triggerTranslation(settings: settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mailSelectionDidChange)) { _ in
            viewModel.triggerTranslation(settings: settings)
        }
        .onChange(of: settings.targetLanguage) { _, _ in
            if viewModel.email != nil {
                viewModel.retranslateCurrentMail(settings: settings)
            }
        }
    }

    @ViewBuilder
    private func renderMainContent() -> some View {
        if let msg = viewModel.email {
            switch viewModel.displayMode {
            case .bilingual:
                BilingualEmailView(paragraphs: msg.paragraphs, isBilingual: true)
            case .translatedOnly:
                BilingualEmailView(paragraphs: msg.paragraphs, isBilingual: false)
            case .summaryAndReply:
                SummaryAndReplyView(
                    summary: msg.summary,
                    actionItems: msg.actionItems,
                    replySuggestions: msg.replySuggestions
                )
            }
        } else {
            EmptyStateView(onTrigger: {
                viewModel.triggerTranslation(settings: settings)
            })
        }
    }
}

// MARK: - 辅助子视图
private struct EmptyStateView: View {
    let onTrigger: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "envelope.open")
                .font(.system(size: 40))
                .foregroundColor(.secondary.opacity(0.6))

            Text("等待获取邮件")
                .font(.system(size: 14, weight: .semibold))

            Text("在 Apple Mail 中选择一封邮件后，\n点击下方按钮或按 ⌥+T 自动抓取并翻译")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .padding(.horizontal, 20)

            Button(action: onTrigger) {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                    Text("抓取当前邮件并翻译")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .padding(.top, 6)
        }
        .padding()
    }
}

private struct WaitingForSelectionView: View {
    let onManualRetry: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.12))
                    .frame(width: 64, height: 64)
                Image(systemName: "envelope.badge.shield.half.filled")
                    .font(.system(size: 30))
                    .foregroundColor(.blue)
            }

            VStack(spacing: 6) {
                Text("等待选择邮件")
                    .font(.system(size: 15, weight: .semibold))

                Text("请在 Apple Mail 邮件列表中点击选择一封邮件\n浮窗将自动感应并即刻逐段翻译")
                    .font(.system(size: 12))
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                    .lineSpacing(3)
                    .padding(.horizontal, 28)
            }

            Button(action: onManualRetry) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.clockwise")
                    Text("重新检测 (Retry)")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .padding(.top, 4)
        }
        .padding()
    }
}

private struct ErrorStateView: View {
    let errorMessage: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 34))
                .foregroundColor(.orange)

            Text("操作未完成")
                .font(.system(size: 14, weight: .bold))

            Text(errorMessage)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button(action: onRetry) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                    Text("重试 (Retry)")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .padding(.top, 4)
        }
        .padding()
    }
}

struct VisualEffectBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
