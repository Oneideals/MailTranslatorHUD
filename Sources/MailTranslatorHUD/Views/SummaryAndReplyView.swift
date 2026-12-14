import SwiftUI
import AppKit

struct SummaryAndReplyView: View {
    let summary: String?
    let actionItems: [String]
    let replySuggestions: [ReplySuggestion]
    var mailId: String? = nil
    var isLoading: Bool = false
    var errorMessage: String? = nil
    var onRetry: () -> Void = {}

    @State private var copiedTone: String? = nil
    @State private var mailSentTone: String? = nil
    @State private var replyError: String? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 1. AI 一句话速览
                VStack(alignment: .leading, spacing: 8) {
                    Label("核心要旨速览", systemImage: "sparkles")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.purple)

                    if isLoading {
                        ProgressView("正在生成摘要与回复建议…")
                            .controlSize(.small)
                    }
                    Text(errorMessage ?? summary ?? "正文就绪后将在此生成摘要；系统离线翻译不提供 AI 摘要。")
                        .font(.system(size: 13))
                        .foregroundColor(.primary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                    if errorMessage != nil && !isLoading {
                        Button("重试摘要", action: onRetry)
                            .buttonStyle(.bordered)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.purple.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.purple.opacity(0.18), lineWidth: 1)
                )

                // 2. 待办与行动要点
                if !actionItems.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("关键行动要点 (Action Items)", systemImage: "checklist")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.blue)

                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(actionItems.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.blue)
                                        .font(.system(size: 11))
                                        .padding(.top, 2)
                                    Text(item)
                                        .font(.system(size: 12))
                                        .foregroundColor(.primary)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.blue.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.blue.opacity(0.15), lineWidth: 1)
                    )
                }

                if let replyError {
                    Text(replyError).font(.system(size: 11)).foregroundColor(.orange)
                }

                // 3. 智能回复建议
                VStack(alignment: .leading, spacing: 10) {
                    Label("快捷回复草稿建议", systemImage: "arrowshape.turn.up.left.2.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.accentColor)

                    if replySuggestions.isEmpty {
                        Text("暂无回复建议")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(replySuggestions) { suggestion in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(suggestion.tone)
                                        .font(.system(size: 11, weight: .semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                        .foregroundColor(.accentColor)

                                    Spacer()

                                    // 复制草稿
                                    Button(action: {
                                        copyDraft(suggestion)
                                    }) {
                                        HStack(spacing: 3) {
                                            Image(systemName: copiedTone == suggestion.tone ? "checkmark" : "doc.on.doc")
                                            Text(copiedTone == suggestion.tone ? "已复制" : "复制")
                                        }
                                        .font(.system(size: 11))
                                    }
                                    .buttonStyle(.borderless)

                                    // 直接在 Mail 中打开并填入
                                    Button(action: {
                                        replyDirectlyInMail(suggestion)
                                    }) {
                                        HStack(spacing: 3) {
                                            Image(systemName: mailSentTone == suggestion.tone ? "checkmark.circle" : "envelope.badge.arrow.forward")
                                            Text(mailSentTone == suggestion.tone ? "已调起回复" : "在 Mail 中回复")
                                        }
                                        .font(.system(size: 11))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }

                                Text(suggestion.text)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(NSColor.textBackgroundColor).opacity(0.5))
                                    .cornerRadius(6)
                                    .textSelection(.enabled)
                            }
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.5))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                            )
                        }
                    }
                }

                Spacer(minLength: 20)
            }
            .padding(14)
        }
    }

    private func copyDraft(_ suggestion: ReplySuggestion) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(suggestion.text, forType: .string)
        copiedTone = suggestion.tone
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedTone == suggestion.tone { copiedTone = nil }
        }
    }

    private func replyDirectlyInMail(_ suggestion: ReplySuggestion) {
        guard let mailId else {
            replyError = "无法确认原邮件，请重新抓取邮件后再回复。"
            return
        }
        let success = MailScriptService.shared.createReplyInMail(replyBody: suggestion.text, expectedMailId: mailId)
        if success {
            replyError = nil
            mailSentTone = suggestion.tone
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                if mailSentTone == suggestion.tone { mailSentTone = nil }
            }
        } else {
            replyError = "无法打开回复，请确认 Mail 当前选中的邮件与面板一致。"
        }
    }
}
