import AppKit
import ClipboardFeature
import MacPreferences
import MacShared
import OSLog
import iSnipsterCore

enum ClipboardPastePermissionResponse { case enableAccess, copyOnly, dismiss }

@MainActor
protocol ClipboardPastePresentation: AnyObject {
    func dismissForPaste(completion: @escaping @MainActor () -> Void)
    func showPastePermission(destinationName: String?, response: @escaping @MainActor (ClipboardPastePermissionResponse) -> Void)
    func closePastePermissionPrompt()
    func resumeAfterPastePrompt()
    func pasteFailed(_ error: Error)
}

/// 一次粘贴的内容、目标和任务归属。动画与授权窗口仅通过回调参与，不拥有业务 Task。
@MainActor
final class ClipboardPasteCoordinator {
    private static let logger = Logger(subsystem: "com.isnipster", category: "clipboard.paste")

    private struct Request {
        let id: UUID
        let target: ClipboardFocusTarget
        var changeCount: Int?
    }
    weak var presentation: (any ClipboardPastePresentation)?
    private let controller: ClipboardController
    private let writer: any ClipboardWriting
    private let client: any PasteboardClient
    private let directPaste = DirectPasteService()
    private var request: Request?
    private var task: Task<Void, Never>?

    init(controller: ClipboardController, writer: any ClipboardWriting, client: any PasteboardClient) {
        self.controller = controller
        self.writer = writer
        self.client = client
    }

    func cancel() {
        request = nil
        task?.cancel()
        task = nil
        presentation?.closePastePermissionPrompt()
    }

    func copy(_ entry: ClipboardEntry, asPlainText: Bool) {
        begin(entry, asPlainText: asPlainText, target: nil)
    }

    func paste(_ entry: ClipboardEntry, asPlainText: Bool, target: ClipboardFocusTarget) {
        begin(entry, asPlainText: asPlainText, target: target)
    }

    private func begin(_ entry: ClipboardEntry, asPlainText: Bool, target: ClipboardFocusTarget?) {
        cancel()
        if case let .files(urls) = entry.content,
           urls.contains(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            controller.scheduleMaintenance()
            presentation?.pasteFailed(AppFailure.unavailable(AppText.text("文件暂时无法访问，请确认文件位置和访问权限后重试")))
            return
        }
        let id = UUID()
        let action = target == nil ? "copy" : "paste"
        let targetBundleID = target?.application?.bundleIdentifier ?? "none"
        let hasLocalWindow = target?.window != nil
        Self.logger.info("action=\(action, privacy: .public) id=\(id.uuidString, privacy: .public) target=\(targetBundleID, privacy: .public) localWindow=\(hasLocalWindow)")
        request = Request(id: id, target: target ?? ClipboardFocusTarget(application: nil), changeCount: nil)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                if target?.application?.bundleIdentifier == "com.apple.finder",
                   case let .imagePNG(data, _, _) = entry.content {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyyMMdd-HHmmss"
                    try await writer.writePNGFile(data,
                        suggestedName: "iSnipster-\(formatter.string(from: .now)).png", recording: nil)
                    controller.markUsed(entry)
                } else {
                    try await controller.activate(entry, asPlainText: asPlainText)
                }
                try Task.checkCancellation()
                guard request?.id == id else { return }
                request?.changeCount = client.changeCount
                task = nil
                if target == nil { finish(id); return }
                continuePaste(id)
            } catch {
                handle(error, id: id)
            }
        }
    }

    private func isCurrent(_ id: UUID) -> Bool {
        guard let request, request.id == id else { return false }
        return request.changeCount == nil || request.changeCount == client.changeCount
    }

    private func continuePaste(_ id: UUID) {
        guard isCurrent(id), let target = request?.target else { finish(id); return }
        // 跨应用粘贴需要先处理授权，目标应用尚未识别到也不能静默跳过。
        // 本应用窗口内的粘贴由响应者处理，不需要辅助功能授权。
        if target.window == nil, !AppPermission.directPaste.isGranted {
            requestPermission(id)
            return
        }
        presentation?.dismissForPaste { [weak self] in
            guard let self, isCurrent(id) else { self?.finish(id); return }
            if target.window != nil {
                target.pasteLocally()
                finish(id)
            } else {
                sendPaste(to: target.application, id: id)
            }
        }
    }

    private func sendPaste(to application: NSRunningApplication?, id: UUID) {
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await directPaste.sendPasteShortcut(to: application, isCurrent: { [weak self] in
                    self?.isCurrent(id) == true
                })
                finish(id)
            } catch {
                guard isCurrent(id) else { finish(id); return }
                if let failure = error as? AppFailure, case .permissionDenied = failure {
                    task = nil
                    requestPermission(id)
                } else {
                    handle(error, id: id)
                }
            }
        }
    }

    private func requestPermission(_ id: UUID) {
        guard isCurrent(id), let target = request?.target else { finish(id); return }
        if AppPreferences.Clipboard.suppressesDirectPastePermissionPrompt.read() {
            Self.logger.info("action=permissionPromptSuppressed id=\(id.uuidString, privacy: .public)")
            dismissAndRestore(target, id: id)
            return
        }
        Self.logger.info("action=showPermissionPrompt id=\(id.uuidString, privacy: .public)")
        presentation?.showPastePermission(destinationName: target.application?.localizedName) { [weak self] response in
            guard let self, request?.id == id else {
                self?.finish(id)
                self?.presentation?.resumeAfterPastePrompt()
                return
            }
            switch response {
            case .enableAccess:
                Self.logger.info("action=requestSystemPermission id=\(id.uuidString, privacy: .public)")
                // 授权是用户的独立意图，不依赖剪贴板内容和收起动画是否仍然有效。
                // dismissPanel 在重复关闭或动画被中断时可能不调用 completion。
                finish(id)
                presentation?.dismissForPaste(completion: {})
                AppPermission.directPaste.requestAccess()
            case .copyOnly:
                guard isCurrent(id) else {
                    finish(id)
                    presentation?.resumeAfterPastePrompt()
                    return
                }
                dismissAndRestore(target, id: id)
            case .dismiss:
                finish(id)
                presentation?.resumeAfterPastePrompt()
            }
        }
    }

    private func dismissAndRestore(_ target: ClipboardFocusTarget, id: UUID) {
        presentation?.dismissForPaste { [weak self] in
            guard let self, isCurrent(id) else { self?.finish(id); return }
            finish(id)
            target.restore()
        }
    }

    private func handle(_ error: Error, id: UUID) {
        guard request?.id == id else { return }
        let cancelled = Task.isCancelled || TaskCancellation.isCancellation(error)
        finish(id)
        guard !cancelled else { return }
        AppDiagnostics.failure(error, stage: "clipboard.paste", requestID: id)
        presentation?.pasteFailed(error)
    }

    private func finish(_ id: UUID) {
        guard request?.id == id else { return }
        request = nil
        task = nil
    }
}
