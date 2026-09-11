import SwiftUI
import AppKit

struct BilingualEmailView: View {
    let paragraphs: [EmailParagraph]
    let isBilingual: Bool
    @State private var copiedIndex: Int? = nil
    @State private var hasCopiedAll: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // 工具条：快捷复制整篇译文
            HStack {
                Text(isBilingual ? "逐段双语对照 (\(paragraphs.count) 段)" : "译文正文")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)

                Spacer()

                Button(action: copyAllTranslations) {
                    HStack(spacing: 4) {
                        Image(systemName: hasCopiedAll ? "checkmark" : "doc.on.doc")
                        Text(hasCopiedAll ? "已复制全文" : "复制全部译文")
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
                LazyVStack(spacing: 12) {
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
        VStack(alignment: .leading, spacing: 6) {
            // 原文 (双语模式下显示)
            if isBilingual {
                Text(paragraph.original)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                Divider()
                    .padding(.vertical, 2)
            }

            // 译文
            HStack(alignment: .top) {
                if let translated = paragraph.translated {
                    Text(translated)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } else if paragraph.isLoading {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("翻译中...")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text(paragraph.original)
                        .font(.system(size: 13))
                        .foregroundColor(.primary)
                        .textSelection(.enabled)
                }

                Spacer()

                // 悬停复制单段
                if isHovering || isCopied {
                    Button(action: onCopy) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10))
                            .foregroundColor(isCopied ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("复制此段译文")
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .onHover { hovering in
            isHovering = hovering
        }
    }
}
