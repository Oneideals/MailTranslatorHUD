import SwiftUI

public struct HUDContentView: View {
    @StateObject private var settings = AppSettings.shared
    @State private var email: EmailMessage? = nil
    @State private var status: TranslationStatus = .idle
    @State private var displayMode: ViewDisplayMode = .bilingual
    @State private var showingSettings: Bool = false

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            // 顶部导航与邮件信息栏
            EmailHeaderView(
                email: email,
                displayMode: $displayMode,
                settings: settings,
                onRefresh: {
                    triggerTranslation()
                },
                onClose: {
                    HUDWindowManager.shared.hide()
                }
            )

            Divider()

            // 核心内容区
            ZStack {
                switch status {
                case .loadingMail, .translating:
                    LoadingStateView(status: status)
                case .error(let message):
                    ErrorStateView(errorMessage: message, onRetry: triggerTranslation)
                case .idle:
                    if email == nil {
                        EmptyStateView(onTrigger: triggerTranslation)
                    } else {
                        renderMainContent()
                    }
                case .success:
                    renderMainContent()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // 底部状态栏
            HStack {
                Circle()
                    .fill(statusIndicatorColor)
                    .frame(width: 7, height: 7)

                Text(status.message)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)

                Spacer()

                if let count = email?.paragraphs.count, count > 0 {
                    Text("\(count) 个段落")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }

                Button(action: { showingSettings = true }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .help("偏好设置")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
        }
        .frame(minWidth: 420, minHeight: 520)
        .background(VisualEffectBlur(material: .sidebar, blendingMode: .behindWindow))
        .sheet(isPresented: $showingSettings) {
            SettingsView(settings: settings)
        }
        .onAppear {
            triggerTranslation()
        }
        .onChange(of: settings.targetLanguage) { _, _ in
            if email != nil {
                retranslateCurrentMail()
            }
        }
    }

    @ViewBuilder
    private func renderMainContent() -> some View {
        if let msg = email {
            switch displayMode {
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
            EmptyStateView(onTrigger: triggerTranslation)
        }
    }

    private var statusIndicatorColor: Color {
        switch status {
        case .idle: return .secondary
        case .loadingMail, .translating: return .orange
        case .success: return .green
        case .error: return .red
        }
    }

    // MARK: - 业务逻辑
    public func triggerTranslation() {
        status = .loadingMail
        let config = settings.toConfig()
        let targetLang = settings.targetLanguage

        Task {
            do {
                let rawData = try MailScriptService.shared.fetchSelectedMail()

                let paragraphs = TranslationService.shared.splitIntoParagraphs(text: rawData.content)
                var newEmail = EmailMessage(
                    subject: rawData.subject,
                    sender: rawData.sender,
                    date: rawData.date,
                    rawContent: rawData.content,
                    paragraphs: paragraphs
                )

                await MainActor.run {
                    self.email = newEmail
                    self.status = .translating(progress: 0.1)
                }

                let result = try await TranslationService.shared.translateEmail(
                    message: newEmail,
                    targetLang: targetLang,
                    config: config
                )

                await MainActor.run {
                    self.email = result
                    self.status = .success
                }
            } catch {
                await MainActor.run {
                    self.status = .error(error.localizedDescription)
                }
            }
        }
    }

    private func retranslateCurrentMail() {
        guard let current = email else { return }
        status = .translating(progress: 0.1)
        let config = settings.toConfig()
        let targetLang = settings.targetLanguage

        Task {
            do {
                let result = try await TranslationService.shared.translateEmail(
                    message: current,
                    targetLang: targetLang,
                    config: config
                )
                await MainActor.run {
                    self.email = result
                    self.status = .success
                }
            } catch {
                await MainActor.run {
                    self.status = .error(error.localizedDescription)
                }
            }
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

private struct LoadingStateView: View {
    let status: TranslationStatus
    @State private var elapsedSeconds: Int = 0
    @State private var timer: Timer? = nil

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .scaleEffect(1.2)

            VStack(spacing: 4) {
                Text(status.message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)

                if elapsedSeconds > 2 {
                    Text("已耗时 \(elapsedSeconds) 秒\(elapsedSeconds > 15 ? " · AI 正在进行深度推理与翻译..." : "")")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding()
        .onAppear {
            elapsedSeconds = 0
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                elapsedSeconds += 1
            }
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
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
