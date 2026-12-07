import MacShared
import MacScreenshotSupport
// 阅读路线
// freeze 通过矩形截图从系统获取一张整屏图；crop 只操作内存。
// 异步系统 API 不等于立即响应 Task.cancel，必须在返回后重新检查。
// 官方参考（ScreenCaptureKit 单帧截图）：https://developer.apple.com/documentation/screencapturekit/scscreenshotmanager

// 框架分工：ScreenCaptureKit 向 WindowServer 请求屏幕帧；CoreGraphics 提供位图和坐标类型。
// Feature 层只看到 ScreenCapturing 协议，不依赖这些系统框架。
import CaptureFeature
import CoreGraphics
import Foundation
import ScreenCaptureKit
import iSnipsterCore

/// 先冻结鼠标所在屏幕，再从同一张图片中裁剪选区。
/// 系统请求直接使用原生 async 接口；取消后的界面恢复由操作入口负责。
public struct ScreenCaptureKitClient: ScreenCapturing {
    public init() {}

    /// 向系统请求目标显示器的帧，并包装成不可变会话输入；系统错误在边界转换为 AppFailure。
    public func freeze(target: ScreenCaptureTarget) async throws -> FrozenScreenFrame {
        // Task.checkCancellation 不会主动终止系统 XPC 请求；它是协作式检查点，确保取消后不把迟到图片交给 UI。
        try Task.checkCancellation()
        do {
            // CGImage 是不可变像素缓冲的轻量引用，不等于 NSImage（后者还带 AppKit 展示语义）。
            // SCScreenshotManager 是 ScreenCaptureKit 提供的单帧截图 API；系统在这里完成授权和跨进程捕获。
            let image = try await SCScreenshotManager.captureImage(in: target.rectInCaptureSpace)
            // 系统请求不一定响应取消，返回后必须先检查再交付图片。
            try Task.checkCancellation()
            return FrozenScreenFrame(target: target, image: RasterImage(cgImage: image))
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            if let failure = error as? AppFailure { throw failure }
            throw Self.captureFailure(error, message: "截图失败：%@")
        }
    }

    /// 遵守异步端口签名，但内部执行纯内存裁剪；async 并不代表每个方法内部都有 await。
    public func crop(
        selection: ScreenSelection,
        from frozenFrame: FrozenScreenFrame
    ) async throws -> RasterImage {
        try Task.checkCancellation()
        return try frozenFrame.cropped(to: selection)
    }

    /// 先按 NSError 的域和代码识别授权拒绝，其余错误保留系统原因并转换为业务失败。
    private static func captureFailure(_ error: Error, message: String) -> AppFailure {
        // NSError 是 Foundation 的错误类；domain + code 组合用于区分系统框架的错误种类。
        // Swift Error 没有要求所有错误都声明枚举 case，因此在平台边界转换为本项目 AppFailure。
        let systemError = error as NSError
        if systemError.domain == SCStreamErrorDomain,
           systemError.code == SCStreamError.Code.userDeclined.rawValue {
            AppDiagnostics.failure(OperationFailure(category: .permission, stage: "capture.system",
                message: AppPermission.screenCapture.denialMessage, underlying: error), stage: "capture.system")
            return .permissionDenied(AppPermission.screenCapture.denialMessage)
        }
        AppDiagnostics.failure(OperationFailure(category: .systemService, stage: "capture.system",
            message: error.localizedDescription, underlying: error), stage: "capture.system")
        return .operationFailed(AppText.format(message, error.localizedDescription))
    }
}
