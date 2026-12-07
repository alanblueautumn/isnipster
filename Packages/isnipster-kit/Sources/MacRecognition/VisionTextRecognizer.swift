import Foundation
import MacShared
import RecognitionFeature
import iSnipsterCore
import Vision

/// Vision、缩图及字符定位都在独立 actor 内执行。缓存只属于截图会话。
public actor VisionTextRecognizer: TextRecognizing {
    private struct CacheKey: Hashable {
        let sessionID: UUID
        let imageID: UUID
        let languages: [String]
        let maximumDimension: Int
    }

    private struct CacheEntry {
        let key: CacheKey
        let observations: [VNRecognizedTextObservation]
        var characters: [OCRTextRegion]?
    }

    /// cancel 必须能从 actor 外到达正在执行的同步 perform，不能排到它后面。
    /// Vision 支持取消进行中的 request；这里不从取消回调读取 results 或修改配置。
    private final class RequestCancellation: @unchecked Sendable {
        let request: VNRecognizeTextRequest
        init(_ request: VNRecognizeTextRequest) { self.request = request }
        func cancel() { request.cancel() }
    }

    private var cache: [CacheEntry] = []
    public init() {}

    public func clearCache(sessionID: UUID) {
        cache.removeAll { $0.key.sessionID == sessionID }
    }

    public func recognize(image: RasterImage, options: TextRecognitionOptions) async throws -> [OCRTextRegion] {
        try ImageProcessingContext.checkCancellation()
        let key = ImageProcessingContext.current.map {
            CacheKey(sessionID: $0.sessionID, imageID: image.id, languages: options.languages,
                     maximumDimension: options.maximumDimension)
        }
        var entry = key.flatMap { key in cache.first { $0.key == key } }
        let measurement = ProcessingMeasurement("ocr.recognition")
        let cached = entry != nil
        await ImageProcessingContext.report(.recognizingText)

        let observations: [VNRecognizedTextObservation]
        if let entry {
            observations = entry.observations
        } else {
            try ImageProcessingContext.checkCancellation()
            let preparation = ProcessingMeasurement("ocr.prepare")
            let input = try Self.downsample(image, maximumDimension: options.maximumDimension)
            preparation.finish(width: input.width, height: input.height)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = options.languages.isEmpty
            if !options.languages.isEmpty { request.recognitionLanguages = options.languages }
            let cancellation = RequestCancellation(request)
            do {
                try await withTaskCancellationHandler {
                    try ImageProcessingContext.checkCancellation()
                    let handler = VNImageRequestHandler(cgImage: input, options: [:])
                    try handler.perform([request])
                    try ImageProcessingContext.checkCancellation()
                } onCancel: {
                    cancellation.cancel()
                }
            } catch {
                try ImageProcessingContext.checkCancellation()
                throw AppFailure.operationFailed(AppText.format("OCR 识别失败：%@", error.localizedDescription))
            }
            observations = request.results ?? []
            if let key { entry = CacheEntry(key: key, observations: observations) }
        }
        measurement.finish(width: image.pixelWidth, height: image.pixelHeight,
                           count: observations.count, cached: cached)
        try ImageProcessingContext.checkCancellation()

        let regions: [OCRTextRegion]
        if options.includesCharacters, let characters = entry?.characters {
            regions = characters
        } else {
            if options.includesCharacters { await ImageProcessingContext.report(.locatingCharacters) }
            let geometry = ProcessingMeasurement("ocr.geometry")
            regions = try Self.regions(from: observations, includesCharacters: options.includesCharacters)
            geometry.finish(count: regions.reduce(0) { $0 + $1.characters.count })
            if options.includesCharacters { entry?.characters = regions }
        }
        try ImageProcessingContext.checkCancellation()
        // 限制缓存体积；关闭会话后由调用者显式清理，原图不保存在识别器中。
        if let entry, regions.reduce(0, { $0 + $1.text.utf8.count }) <= 128_000 {
            cache.removeAll { $0.key == entry.key }
            cache.append(entry)
            if cache.count > 4 { cache.removeFirst(cache.count - 4) }
        }
        return regions
    }

    private static func regions(from observations: [VNRecognizedTextObservation],
                                includesCharacters: Bool) throws -> [OCRTextRegion] {
        try observations.compactMap { observation in
            try ImageProcessingContext.checkCancellation()
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, candidate.confidence >= 0.25 else { return nil }
            var characters: [OCRCharacterRegion] = []
            if includesCharacters, let range = candidate.string.range(of: text) {
                let count = max(text.count, 1)
                var index = range.lowerBound
                var offset = 0
                while index < range.upperBound {
                    if offset.isMultiple(of: 64) { try ImageProcessingContext.checkCancellation() }
                    let next = candidate.string.index(after: index)
                    let characterRange = index..<next
                    let precise = try? candidate.boundingBox(for: characterRange)
                    let fallback = observation.boundingBox
                    let width = fallback.width / CGFloat(count)
                    let rect = precise?.boundingBox ?? CGRect(
                        x: fallback.minX + CGFloat(offset) * width, y: fallback.minY,
                        width: width, height: fallback.height
                    )
                    characters.append(OCRCharacterRegion(text: String(candidate.string[characterRange]),
                        normalizedRect: rect, hasPreciseBounds: precise != nil))
                    offset += 1
                    index = next
                }
            }
            return OCRTextRegion(text: text, confidence: candidate.confidence,
                                 normalizedRect: observation.boundingBox, characters: characters)
        }
    }

    private static func downsample(_ image: RasterImage, maximumDimension: Int) throws -> CGImage {
        let source = image.cgImage
        let longestSide = max(source.width, source.height)
        guard maximumDimension > 0, longestSide > maximumDimension else { return source }
        try ImageProcessingContext.checkCancellation()
        let scale = CGFloat(maximumDimension) / CGFloat(longestSide)
        let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(source.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return source }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        try ImageProcessingContext.checkCancellation()
        return context.makeImage() ?? source
    }
}
