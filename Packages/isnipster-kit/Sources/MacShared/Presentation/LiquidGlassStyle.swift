// 阅读路线
// 在 View 扩展里统一原生玻璃样式、按钮和容器。
// @ViewBuilder 允许分支产生不同具体 View 类型；some View 隐藏类型细节但仍由编译器静态确定。
// 官方参考（SwiftUI 玻璃效果）：https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views

import SwiftUI

/// 为 SwiftUI 视图提供统一的 Liquid Glass 样式，调用方式类似组合 CSS 工具类。
public extension View {
    func isnipsterGlass<S: Shape>(
        _ shape: S,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        glassEffect(
            Glass.regular.tint(tint).interactive(interactive),
            in: shape
        )
    }

    @ViewBuilder
    func isnipsterGlassButton(prominent: Bool = false) -> some View {
        if prominent {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.glass)
        }
    }

    /// 邻近的玻璃控件统一批处理，减少重复材质渲染并保留系统的融合过渡。
    func isnipsterGlassContainer(spacing: CGFloat = 8) -> some View {
        GlassEffectContainer(spacing: spacing) {
            self
        }
    }
}
