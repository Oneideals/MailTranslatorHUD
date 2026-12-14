import SwiftUI
import AppKit

struct BilingualEmailView: View {
    let paragraphs: [EmailParagraph]
    let isBilingual: Bool
    @State private var copiedIndex: Int? = nil
    @State private var hasCopiedAll: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // 工具条：快捷复制整篇正文/译文
            let isAllUntranslatedOrSame = !paragraphs.isEmpty && paragraphs.allSatisfy { ($0.translated == nil || $0.translated == $0.original) && !$0.isLoading && $0.translationError == nil }

            HStack {
                Text(isAllUntranslatedOrSame ? "正文 (\(paragraphs.count) 段 · 无需重译)" : (isBilingual ? "逐段双语对照 (\(paragraphs.count) 段)" : "译文正文"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: copyAllTranslations) {
                    HStack(spacing: 4) {
                        Image(systemName: hasCopiedAll ? "checkmark" : "doc.on.doc")
                        Text(hasCopiedAll ? "已复制全文" : (isAllUntranslatedOrSame ? "复制全部正文" : "复制全部译文"))
                    }
                    .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color(NSColor.windowBackgroundColor).opacity(0.4))

            Divider()

            // 滚动内容区
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(Array(paragraphs.enumerated()), id: \.element.id) { index, para in
                        ParagraphCardView(
                            index: index,
                            paragraph: para,
                            isBilingual: isBilingual,
                            isCopied: copiedIndex == index,
                            onCopy: {
                                copyText(para.translated ?? para.original)
                                copiedIndex = index
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    if copiedIndex == index { copiedIndex = nil }
                                }
                            }
                        )
                        .id(para.id)
                    }
                }
                .padding(14)
            }
        }
    }

    private func copyAllTranslations() {
        let full = paragraphs.compactMap { $0.translated ?? $0.original }.joined(separator: "\n\n")
        copyText(full)
        hasCopiedAll = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            hasCopiedAll = false
        }
    }

    private func copyText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

private struct ParagraphCardView: View {
    let index: Int
    let paragraph: EmailParagraph
    let isBilingual: Bool
    let isCopied: Bool
    let onCopy: () -> Void

    @State private var isHovering: Bool = false

    var body: some View {
        let isUntranslatedOrSame = (paragraph.translated == nil || paragraph.translated == paragraph.original) && !paragraph.isLoading

        VStack(alignment: .leading, spacing: 8) {
            if let error = paragraph.translationError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
            }
            // 原文 (仅在双语模式且确实存在不同译文时显示，中文免翻译时自动收拢为单栏正文)
            if isBilingual && !isUntranslatedOrSame {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("原文")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 3.5)
                                    .fill(Color.secondary.opacity(0.12))
                            )

                        Text("#\(index + 1)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(.secondary.opacity(0.6))

                        Spacer()
                    }

                    Text(paragraph.original)
                        .font(.system(size: 12.5))
                        .foregroundColor(.secondary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                Divider()
                    .opacity(0.4)
                    .padding(.vertical, 1)
            }

            // 译文/正文部分
            VStack(alignment: .leading, spacing: 5) {
                if isBilingual && !isUntranslatedOrSame {
                    HStack(spacing: 6) {
                        Text("译文")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 3.5)
                                    .fill(Color.accentColor.opacity(0.12))
                            )

                        Spacer()
                    }
                } else {
                    HStack(spacing: 6) {
                        Text("正文")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 3.5)
                                    .fill(Color.secondary.opacity(0.12))
                            )

                        Text("#\(index + 1)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(.secondary.opacity(0.6))

                        Spacer()
                    }
                }

                if let translated = paragraph.translated, !translated.isEmpty {
                    HStack(alignment: .bottom, spacing: 3) {
                        Text(translated)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundColor(.primary)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)

                        if paragraph.isLoading {
                            TypingCursorView()
                        }
                    }
                } else if paragraph.isLoading {
                    ParagraphSkeletonView()
                } else {
                    Text(paragraph.original)
                        .font(.system(size: 13.5))
                        .foregroundColor(.primary)
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color(NSColor.controlBackgroundColor).opacity(0.72))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(isHovering ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1)
        )
        // 使用独立的右上角悬浮层 (Overlay)，不占用卡片文本水平流，彻底避免挤占文字导致换行抖动
        .overlay(alignment: .topTrailing) {
            Button(action: onCopy) {
                HStack(spacing: 3) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10))
                    if isCopied {
                        Text("已复制")
                            .font(.system(size: 10))
                    }
                }
                .foregroundColor(isCopied ? .green : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(NSColor.windowBackgroundColor).opacity(0.92))
                        .shadow(color: Color.black.opacity(0.12), radius: 2, x: 0, y: 1)
                )
            }
            .buttonStyle(.plain)
            .help("复制此段译文")
            .padding(6)
            .opacity((isHovering || isCopied) ? 1.0 : 0.0)
            .animation(.easeInOut(duration: 0.12), value: isHovering || isCopied)
        }
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

private struct ParagraphSkeletonView: View {
    @State private var isAnimating: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("AI 正在实时翻译此段...")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.accentColor.opacity(0.85))
            }
            .padding(.bottom, 2)

            RoundedRectangle(cornerRadius: 3.5)
                .fill(
                    LinearGradient(
                        colors: [
                            Color.secondary.opacity(0.12),
                            Color.secondary.opacity(0.24),
                            Color.secondary.opacity(0.12)
                        ],
                        startPoint: isAnimating ? .leading : .trailing,
                        endPoint: isAnimating ? .trailing : .leading
                    )
                )
                .frame(maxWidth: .infinity)
                .frame(height: 12)

            RoundedRectangle(cornerRadius: 3.5)
                .fill(
                    LinearGradient(
                        colors: [
                            Color.secondary.opacity(0.10),
                            Color.secondary.opacity(0.20),
                            Color.secondary.opacity(0.10)
                        ],
                        startPoint: isAnimating ? .leading : .trailing,
                        endPoint: isAnimating ? .trailing : .leading
                    )
                )
                .frame(width: 180, height: 12)
        }
        .padding(.vertical, 3)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                isAnimating = true
            }
        }
    }
}

private struct TypingCursorView: View {
    @State private var isVisible: Bool = true

    var body: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(Color.accentColor)
            .frame(width: 2, height: 13)
            .opacity(isVisible ? 0.9 : 0.15)
            .animation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true), value: isVisible)
            .onAppear {
                isVisible = false
            }
            .padding(.bottom, 2)
    }
}


