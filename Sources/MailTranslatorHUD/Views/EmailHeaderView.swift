import SwiftUI

struct EmailHeaderView: View {
    let email: EmailMessage?
    @Binding var displayMode: ViewDisplayMode
    @ObservedObject var settings: AppSettings
    let onRefresh: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 顶部操作栏
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "envelope.badge.shield.half.filled")
                        .foregroundColor(.accentColor)
                        .font(.system(size: 14, weight: .bold))
                    Text("Mail Translator HUD")
                        .font(.system(size: 13, weight: .semibold))
                }

                Spacer()

                // 目标语言选择
                Picker("", selection: $settings.targetLanguage) {
                    ForEach(TargetLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 105)

                // 刷新按钮
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help("重新获取当前邮件并翻译 (⌥+T)")

                // 关闭按钮
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.system(size: 14))
                }
                .buttonStyle(.plain)
                .help("关闭面板")
            }

            if let email = email {
                VStack(alignment: .leading, spacing: 4) {
                    Text(email.subject)
                        .font(.system(size: 15, weight: .bold))
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Label(email.sender, systemImage: "person.crop.circle")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)

                        Spacer()

                        Text(email.date)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 4)

                // 视图模式切换
                Picker("模式", selection: $displayMode) {
                    ForEach(ViewDisplayMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background(Material.bar)
    }
}
