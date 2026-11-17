import AppKit
import SwiftUI

/// 截图和辅助功能授权提示共用的主、次按钮外观。
public struct PermissionPromptButtonStyle: ButtonStyle {
    private let isPrimary: Bool

    public init(isPrimary: Bool) {
        self.isPrimary = isPrimary
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: isPrimary ? .semibold : .regular))
            .foregroundStyle(isPrimary ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(
                isPrimary ? Color.blue : Color(nsColor: .controlColor),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
