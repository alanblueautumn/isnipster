import SwiftUI

struct ScreenshotToolbarIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 18, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .accessibilityHidden(true)
    }
}

/// 两行文字之间的实心遮挡块对应截图上实际绘制的打码效果。
struct ScreenshotRedactionIcon: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Capsule().frame(width: 16, height: 1.5)
            RoundedRectangle(cornerRadius: 1.5).frame(width: 18, height: 6)
            Capsule().frame(width: 11, height: 1.5)
        }
        .accessibilityHidden(true)
    }
}
