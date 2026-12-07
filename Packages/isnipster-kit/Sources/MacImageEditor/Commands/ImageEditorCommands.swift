import MacShared
import MacScreenshotSupport
import MacTranslation
import RecognitionFeature
// 阅读路线
// 将文档快照送去渲染、OCR、翻译或打码；打码直接提交文档，其余结果交还调用者。
// 这是编辑器的应用服务层；异步工作前固定输入，恢复后检查取消，避免已关闭会话继续提交。
// 官方参考（Swift 并发与隔离）：https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/

import AppKit
import CaptureFeature
import ColorPickerFeature
import CoreImage
import ImageEditorFeature
import ImageTranslationFeature
import Observation
import iSnipsterCore
import SwiftUI
@preconcurrency import Translation

/// 编辑器的异步用例。类似 Vue composable / Java ApplicationService：
/// 负责 OCR、智能打码和翻译，不创建窗口、不决定控件样式。
/// 窗口控制器拥有 Task 的取消权；本服务在产生副作用前响应取消。
@MainActor
final class ImageEditorCommands {
    private let renderer: any ImageRendering
    private let recognizer: any TextRecognizing
    private let smartRedactionAnalyzer: SmartRedactionAnalyzer
    private let translationPipeline: ImageTranslationPipeline
    private let recognitionMaximumDimension: @MainActor () -> Int
    private var renderedImages: [UUID: (version: UUID, image: RasterImage)] = [:]
    private var translationSources: [UUID: (outputID: UUID, image: RasterImage)] = [:]

    init(renderer: any ImageRendering, recognizer: any TextRecognizing,
         translationPipeline: ImageTranslationPipeline,
         recognitionMaximumDimension: @escaping @MainActor () -> Int) {
        self.renderer = renderer
        self.recognizer = recognizer
        self.smartRedactionAnalyzer = SmartRedactionAnalyzer(recognizer: recognizer)
        self.translationPipeline = translationPipeline
        self.recognitionMaximumDimension = recognitionMaximumDimension
    }

    func endSession(_ id: UUID) {
        renderedImages[id] = nil
        translationSources[id] = nil
        Task { [recognizer] in await recognizer.clearCache(sessionID: id) }
    }

    private func preparedImage(document: ImageDocument) async throws -> RasterImage {
        try ImageProcessingContext.checkCancellation()
        await ImageProcessingContext.report(.preparingImage)
        let snapshot = document.snapshot()
        let measurement = ProcessingMeasurement("image.prepare")
        if let cached = renderedImages[document.id], cached.version == snapshot.contentVersion {
            measurement.finish(width: cached.image.pixelWidth, height: cached.image.pixelHeight, cached: true)
            return cached.image
        }
        let image = try await renderer.render(document: snapshot)
        try ImageProcessingContext.checkCancellation()
        renderedImages[document.id] = (snapshot.contentVersion, image)
        measurement.finish(width: image.pixelWidth, height: image.pixelHeight)
        return image
    }

    /// OCR 返回自然阅读顺序的文字区域；展示和单区复制由编辑会话处理。
    func recognize(document: ImageDocument) async throws -> [OCRTextRegion] {
        try Task.checkCancellation()
        let image = try await preparedImage(document: document)
        try Task.checkCancellation()
        let regions = try await recognizer.recognize(
            image: image,
            options: TextRecognitionOptions(maximumDimension: recognitionMaximumDimension())
        )
        guard !regions.isEmpty else {
            throw AppFailure.invalidData(AppText.text("所选区域没有识别到文字"))
        }

        // 先按严格次序建立行，再按行内横坐标排序。不能在比较器里用两两 Y 差
        // 判断“同一行”，这种近似关系不传递，会出现 A < B < C < A。
        let topToBottom = regions.enumerated().sorted { lhs, rhs in
            let left = lhs.element.normalizedRect
            let right = rhs.element.normalizedRect
            if left.midY != right.midY { return left.midY > right.midY }
            if left.minX != right.minX { return left.minX < right.minX }
            return lhs.offset < rhs.offset
        }
        var rows: [[(offset: Int, element: OCRTextRegion)]] = []
        for region in topToBottom {
            if let anchor = rows.last?.first?.element.normalizedRect,
               abs(anchor.midY - region.element.normalizedRect.midY)
                    <= min(anchor.height, region.element.normalizedRect.height) * 0.5 {
                rows[rows.count - 1].append(region)
            } else {
                rows.append([region])
            }
        }
        // 先建立近似同一行的分组，再按 X 排序；最后 flatMap 展平，形成 OCR 选择与复制的阅读顺序。
        let ordered = rows.flatMap { row in
            row.sorted { lhs, rhs in
                let leftX = lhs.element.normalizedRect.minX
                let rightX = rhs.element.normalizedRect.minX
                return leftX == rightX ? lhs.offset < rhs.offset : leftX < rightX
            }.map(\.element)
        }
        try Task.checkCancellation()
        return ordered
    }

    /// 智能打码的用例边界：分析算法交给独立管道，这里只读取基底图并一次性提交撤销命令。
    func smartRedaction(document: ImageDocument) async throws -> Int {
        // 智能打码识别基底原图，避免用户已有遮挡影响候选识别；结果恢复时再追加到当前操作列表。
        let sourceImage = document.original
        let regions = try await smartRedactionAnalyzer.analyze(sourceImage,
            maximumDimension: recognitionMaximumDimension())
        try Task.checkCancellation()
        guard !regions.isEmpty else {
            throw AppFailure.invalidData(AppText.text("没有检测到需要遮盖的敏感信息"))
        }

        let imageSize = document.imageSize
        let color = document.strokeColor(for: .redaction)
        let operations = regions.map {
            ImageEditOperation.redaction(
                id: UUID(), rect: $0.editorRect(imageSize: imageSize), color: color
            )
        }
        // 保留一次撤销全部自动结果、单击取消单个色块和手动补框的原有交互。
        document.commit(.batch(id: UUID(), operations: operations))
        return operations.count
    }

    /// 翻译前先把当前矢量操作展平，再交给图片内翻译管道；返回的新图继续留在同一编辑器。
    func translate(
        document: ImageDocument,
        sourceLanguage: String?,
        targetLanguage: String,
        fallback: ScreenshotTranslationFallback
    ) async throws -> ImageTranslationResult {
        try ImageProcessingContext.checkCancellation()
        let sourceImage: RasterImage
        if let previous = translationSources[document.id],
           document.original.id == previous.outputID, document.operations.isEmpty {
            sourceImage = previous.image
        } else {
            sourceImage = try await preparedImage(document: document)
        }
        // 语言顺序代表优先级；明确选择的源语言排在前面，不能用 Set.sorted() 打乱。
        let languages = [sourceLanguage ?? fallback.sourceLanguage, "zh-Hans", "en-US"]
        let result = try await translationPipeline.translate(
            image: sourceImage,
            recognitionOptions: TextRecognitionOptions(languages: languages,
                maximumDimension: recognitionMaximumDimension(), includesCharacters: false),
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            fallback: fallback
        )
        try ImageProcessingContext.checkCancellation()
        translationSources[document.id] = (result.image.id, sourceImage)
        return result
    }
}
