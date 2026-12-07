import Foundation

public enum ImageProcessingProgress: Sendable, Equatable {
    case preparingImage
    case recognizingText
    case locatingCharacters
    case analyzingRedaction
    case preparingLanguages
    case translating(completed: Int, total: Int)
    case renderingImage
}

/// 一次编辑任务的截止时间和进度通道。跨 actor 继承，SwiftUI 会话桥接时显式传递。
public struct ImageProcessingContext: Sendable {
    @TaskLocal public static var current: ImageProcessingContext?

    public let requestID: UUID
    public let sessionID: UUID
    public let deadline: ContinuousClock.Instant?
    public let onProgress: @MainActor @Sendable (ImageProcessingProgress) -> Void

    public init(requestID: UUID, sessionID: UUID, deadline: ContinuousClock.Instant?,
                onProgress: @escaping @MainActor @Sendable (ImageProcessingProgress) -> Void) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.deadline = deadline
        self.onProgress = onProgress
    }

    public static func report(_ progress: ImageProcessingProgress) async {
        guard !Task.isCancelled, let context = current else { return }
        await context.onProgress(progress)
    }

    public static func checkCancellation() throws {
        try Task.checkCancellation()
        if let deadline = current?.deadline, ContinuousClock.now >= deadline {
            throw OperationFailure(category: .timeout, stage: "capture.processing",
                                   message: "处理超时，请重试")
        }
    }
}

/// 仅记录尺寸、数量、缓存命中和耗时，不包含截图或文字内容。
public struct ProcessingMeasurement: Sendable {
    private let started = ContinuousClock.now
    private let requestID = ImageProcessingContext.current?.requestID
    private let stage: String

    public init(_ stage: String) { self.stage = stage }

    public func finish(width: Int = 0, height: Int = 0, count: Int = 0, cached: Bool = false) {
        let duration = started.duration(to: ContinuousClock.now).components
        let milliseconds = Double(duration.seconds) * 1_000
            + Double(duration.attoseconds) / 1_000_000_000_000_000
        AppDiagnostics.performance(stage: stage, requestID: requestID, milliseconds: milliseconds,
                                   width: width, height: height, count: count, cached: cached)
    }
}
