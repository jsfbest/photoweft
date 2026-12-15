import SwiftUI
import UserNotifications

struct NotificationSettingsView: View {
    @ObservedObject private var notifications = NotificationManager.shared

    var body: some View {
        BackupCardView(
            title: "通知",
            badge: notificationBadge,
            isDisabled: false
        ) {
            VStack(alignment: .leading, spacing: 14) {
                // Authorization status
                if notifications.authorizationStatus != .authorized {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("系统通知尚未启用")
                            .font(.system(.body, design: .rounded))
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                        Spacer()
                        Button("启用") {
                            if notifications.authorizationStatus == .notDetermined {
                                notifications.requestAuthorization()
                            } else {
                                notifications.openNotificationSettings()
                            }
                        }
                        .buttonStyle(SecondaryButtonStyle(height: 32))
                        .frame(width: 80)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    Divider()
                        .overlay(DesignSystem.Colors.separator)
                }

                // Notification toggles
                VStack(alignment: .leading, spacing: 12) {
                    NotificationToggle(
                        title: "Mac 上传开始",
                        description: "仅用于独立 Mac 上传任务",
                        isOn: $notifications.notifyOnStart
                    )

                    NotificationToggle(
                        title: "Mac 上传完成",
                        description: "仅用于独立 Mac 上传任务的结果",
                        isOn: $notifications.notifyOnCompletion
                    )

                    NotificationToggle(
                        title: "安全暂停与错误",
                        description: "包含匹配或删除异常、超出删除警报阈值",
                        isOn: $notifications.notifyOnError
                    )
                }

                Spacer(minLength: 0)
            }
        }
    }

    private var notificationBadge: StatusBadge {
        switch notifications.authorizationStatus {
        case .authorized:
            return StatusBadge(kind: .success, text: "Enabled")
        case .denied:
            return StatusBadge(kind: .warning, text: "Disabled")
        case .notDetermined:
            return StatusBadge(kind: .muted, text: "Not Set")
        default:
            return StatusBadge(kind: .muted, text: "Unknown")
        }
    }
}

struct NotificationToggle: View {
    let title: String
    let description: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()

            VStack(alignment: .leading, spacing: 2) {
                Text(UIStrings.display(title))
                    .font(.system(.body, design: .rounded))
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                Text(UIStrings.display(description))
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
            }

            Spacer(minLength: 0)
        }
    }
}

#Preview {
    NotificationSettingsView()
        .padding()
        .background(DesignSystem.Colors.windowBackground)
}
