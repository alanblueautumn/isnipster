// 阅读路线
// 统一屏幕捕获与自动粘贴的权限查询、请求；设置入口由系统授权询问窗口提供。
// TCC 授权由系统和用户控制，沙盒 entitlement 是签名能力，两者不能互相替代。
// 官方参考（系统事件与屏幕访问）：https://developer.apple.com/documentation/coregraphics

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

/// 项目权限的统一入口。TCC（Transparency, Consent, and Control）由 macOS 在系统设置中保存，
/// 应用只能“查询 / 请求 / 跳转设置”，没有代码能替用户授予权限；因此预检通过也不等于后续系统操作必然成功。
public enum AppPermission: Sendable, Hashable {
    case screenCapture
    case directPaste

    private static let logger = Logger(subsystem: "com.isnipster", category: "permissions")

    public var isGranted: Bool {
        switch self {
        case .screenCapture:
            // CoreGraphics 的预检不会弹窗，适合刷新 UI 状态；调用时仍可能因系统策略失败。
            CGPreflightScreenCaptureAccess()
        case .directPaste:
            // 与系统“辅助功能”中的应用开关保持一致，不能用其他事件权限代替用户授权。
            AXIsProcessTrusted()
        }
    }

    public var denialMessage: String {
        switch self {
        case .screenCapture:
            AppText.text("截图被系统拒绝，请检查录屏授权后重试。")
        case .directPaste:
            AppText.text("自动粘贴需要授权，请检查辅助功能设置后重试。")
        }
    }

    @MainActor
    @discardableResult
    public func requestAccess() -> Bool {
        // false 仅表示尚未授权，系统询问可能仍在显示，不能据此自动打开设置。
        let grantedBeforeRequest = isGranted
        let permissionName = self == .directPaste ? "accessibility" : "screenCapture"
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let requestID = UUID().uuidString
        Self.logger.info("permission=\(permissionName, privacy: .public) action=request id=\(requestID, privacy: .public) bundle=\(bundleID, privacy: .public) path=\(Bundle.main.bundlePath, privacy: .private) trustedBefore=\(grantedBeforeRequest)")
        guard !grantedBeforeRequest else { return true }
        let granted: Bool
        switch self {
        case .screenCapture:
            // CGRequestScreenCaptureAccess 是触发系统录屏授权流程的 CoreGraphics API；它不提供 await 回调。
            granted = CGRequestScreenCaptureAccess()
        case .directPaste:
            // 剪贴板使用非激活面板；用户明确请求授权后，将本应用带到前台再请求系统提示。
            NSApp.activate()
            // 只请求系统询问窗口，由用户在系统窗口中选择打开设置并手动开启开关。
            // 返回值表示当前信任状态；系统提示异步显示，不能据此直接跳转设置。
            // 键值对应 kAXTrustedCheckOptionPrompt，避免 Swift 6 读取 C 的可变全局变量。
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            granted = AXIsProcessTrustedWithOptions(options)
        }
        // 此处只记录即时信任状态，不把 false 误记成“系统弹窗失败”。
        Self.logger.info("permission=\(permissionName, privacy: .public) action=requestReturned id=\(requestID, privacy: .public) trusted=\(granted)")
        return granted
    }
}

public struct AppPermissionStatus: Sendable {
    public let permission: AppPermission
    public let isGranted: Bool

    public static func current(for permission: AppPermission) -> Self {
        Self(
            permission: permission,
            isGranted: permission.isGranted
        )
    }
}
