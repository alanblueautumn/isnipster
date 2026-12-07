import Foundation
import MacShared
import Observation
import TextTranslationFeature
import iSnipsterCore
@preconcurrency import Translation

// Request 构造后只交给系统消费，不再修改。
extension TranslationSession.Request: @retroactive @unchecked Sendable {}

/// SwiftUI 提供系统会话；请求 ID 隔离取消、超时和迟到的批量结果。
@MainActor
@Observable
public final class AppleTranslationClient: TextTranslating, TranslationSessionControlling {
    public private(set) var configuration: TranslationSession.Configuration?
    public private(set) var configurationRequestID: UUID?

    private struct LanguagePair: Hashable {
        let source: String?
        let target: String
    }

    private struct CacheKey: Hashable {
        let pair: LanguagePair
        // 整批缓存保留上下文，自动语言识别不会误用另一批文本的单句缓存。
        let texts: [String]
    }

    private struct CacheEntry {
        let key: CacheKey
        let results: [String]
        let byteCount: Int
    }

    private struct PendingRequest {
        let id: UUID
        let texts: [String]
        let pair: LanguagePair
        let preparationOnly: Bool
        let context: ImageProcessingContext?
        let waiting: ProcessingMeasurement
        let continuation: CheckedContinuation<[String], Error>
    }

    private var activePair: LanguagePair?
    private var pending: PendingRequest?
    private var consumingID: UUID?
    private var timeoutTask: Task<Void, Never>?
    private var cache: [CacheEntry] = []
    private var languageStatuses: [LanguagePair: (status: LanguageAvailability.Status, checked: ContinuousClock.Instant)] = [:]

    public init() {}

    public func clearCache() { cache.removeAll() }

    private func languageStatus(_ pair: LanguagePair) async throws -> LanguageAvailability.Status? {
        guard let source = pair.source else { return nil }
        if let cached = languageStatuses[pair], cached.checked.duration(to: ContinuousClock.now) < .seconds(60) {
            return cached.status
        }
        let measurement = ProcessingMeasurement("translation.languageAvailability")
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: source), to: Locale.Language(identifier: pair.target))
        measurement.finish()
        try ImageProcessingContext.checkCancellation()
        if languageStatuses.count >= 16 { languageStatuses.removeAll() }
        languageStatuses[pair] = (status, ContinuousClock.now)
        return status
    }

    public func validateLanguages(source: String?, target: String) async throws {
        await ImageProcessingContext.report(.preparingLanguages)
        let status = try await languageStatus(LanguagePair(source: source, target: target))
        if status == .unsupported {
            throw AppFailure.invalidData(AppText.text("系统暂不支持这组翻译语言，请重新选择"))
        }
    }

    public func prepareLanguages(source: String, target: String) async throws {
        guard source != "auto", source != target else {
            throw AppFailure.invalidData(AppText.text("请先选择不同的源语言和目标语言"))
        }
        _ = try await submit(texts: [], pair: LanguagePair(source: source, target: target), preparationOnly: true)
    }

    public func translate(texts: [String], sourceLanguage: String?, targetLanguage: String) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        try ImageProcessingContext.checkCancellation()
        let pair = LanguagePair(source: sourceLanguage, target: targetLanguage)
        let key = CacheKey(pair: pair, texts: texts)
        if let index = cache.firstIndex(where: { $0.key == key }) {
            let cached = cache.remove(at: index)
            cache.append(cached)
            ProcessingMeasurement("translation.batch").finish(count: texts.count, cached: true)
            await ImageProcessingContext.report(.translating(completed: texts.count, total: texts.count))
            try ImageProcessingContext.checkCancellation()
            return cached.results
        }
        return try await submit(texts: texts, pair: pair, preparationOnly: false)
    }

    private func submit(texts: [String], pair: LanguagePair, preparationOnly: Bool) async throws -> [String] {
        guard pending == nil else { throw AppFailure.unavailable(AppText.text(.translationBusy)) }
        try ImageProcessingContext.checkCancellation()
        let id = UUID()
        let context = ImageProcessingContext.current
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = PendingRequest(id: id, texts: texts, pair: pair, preparationOnly: preparationOnly,
                    context: context, waiting: ProcessingMeasurement("translation.waitForSession"),
                    continuation: continuation)
                configurationRequestID = id
                if activePair == pair, configuration != nil {
                    configuration?.invalidate()
                } else {
                    activePair = pair
                    configuration = TranslationSession.Configuration(
                        source: pair.source.map { Locale.Language(identifier: $0) },
                        target: Locale.Language(identifier: pair.target))
                }
                scheduleTimeout(id: id, deadline: context?.deadline ?? ContinuousClock.now.advanced(by: .seconds(300)))
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancelPendingRequest(id: id) }
        }
    }

    private func scheduleTimeout(id: UUID, deadline: ContinuousClock.Instant) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, pending?.id == id else { return }
            let failure = OperationFailure(category: .timeout, stage: "translation.apple",
                                           message: AppText.text(.translationTimeout))
            AppDiagnostics.failure(failure, stage: "translation.apple", requestID: id)
            complete(id: id, result: .failure(failure))
            configuration?.invalidate()
        }
    }

    public func cancelPendingTranslation() {
        guard let id = pending?.id else { return }
        cancelPendingRequest(id: id)
    }

    private func cancelPendingRequest(id: UUID) {
        guard pending?.id == id else { return }
        complete(id: id, result: .failure(CancellationError()))
        configuration?.invalidate()
    }

    /// 所有完成路径在 MainActor 上取走 pending，continuation 恰好恢复一次。
    private func complete(id: UUID, result: Result<[String], Error>) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        if consumingID == id { consumingID = nil }
        request.continuation.resume(with: result)
    }

    func consume(using session: TranslationSession, requestID: UUID?) async {
        guard !Task.isCancelled, let requestID, let request = pending,
              request.id == requestID, consumingID != request.id else { return }
        consumingID = request.id
        defer { if consumingID == request.id { consumingID = nil } }
        request.waiting.finish()
        // translationTask 是另一条任务，显式恢复发起请求时的截止时间与进度回调。
        await ImageProcessingContext.$current.withValue(request.context) {
            do {
                try ImageProcessingContext.checkCancellation()
                let preparation = ProcessingMeasurement("translation.prepareLanguages")
                let status = try await languageStatus(request.pair)
                guard pending?.id == request.id else { return }
                if status == .unsupported {
                    throw AppFailure.invalidData(AppText.text("系统暂不支持这组翻译语言，请重新选择"))
                }
                if request.pair.source != nil, status != .installed {
                    await ImageProcessingContext.report(.preparingLanguages)
                    try await session.prepareTranslation()
                    try ImageProcessingContext.checkCancellation()
                    guard pending?.id == request.id else { return }
                    languageStatuses[request.pair] = (.installed, ContinuousClock.now)
                }
                preparation.finish()
                if request.preparationOnly {
                    complete(id: request.id, result: .success([]))
                    return
                }

                // 自动模式由实际文本确定语言；无源语言时不调用 prepareTranslation。
                if request.pair.source == nil {
                    await ImageProcessingContext.report(.preparingLanguages)
                } else {
                    await ImageProcessingContext.report(.translating(completed: 0, total: request.texts.count))
                }
                try ImageProcessingContext.checkCancellation()
                guard pending?.id == request.id else { return }
                let requests = request.texts.enumerated().map {
                    TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
                }
                let measurement = ProcessingMeasurement("translation.batch")
                let firstResponse = ProcessingMeasurement("translation.firstResponse")
                var results = [String?](repeating: nil, count: requests.count)
                var completed = 0
                var lastProgress = ContinuousClock.now
                // 流式批量响应可能乱序，必须按 clientIdentifier 归位。
                for try await response in session.translate(batch: requests) {
                    try ImageProcessingContext.checkCancellation()
                    guard pending?.id == request.id else { return }
                    guard let identifier = response.clientIdentifier, let index = Int(identifier),
                          results.indices.contains(index), results[index] == nil else {
                        throw AppFailure.invalidData(AppText.text("翻译结果与原文区域不匹配"))
                    }
                    results[index] = response.targetText
                    completed += 1
                    if completed == 1 { firstResponse.finish(count: requests.count) }
                    if completed == 1 || completed == requests.count || lastProgress.duration(to: ContinuousClock.now) >= .milliseconds(80) {
                        await ImageProcessingContext.report(.translating(completed: completed, total: requests.count))
                        lastProgress = ContinuousClock.now
                    }
                }
                try ImageProcessingContext.checkCancellation()
                guard pending?.id == request.id else { return }
                guard completed == request.texts.count else {
                    throw AppFailure.invalidData(AppText.text("翻译结果数量与原文不一致"))
                }
                let translated = results.compactMap { $0 }
                measurement.finish(count: translated.count)
                remember(texts: request.texts, pair: request.pair, results: translated)
                complete(id: request.id, result: .success(translated))
            } catch {
                guard pending?.id == request.id else { return }
                if Task.isCancelled || TaskCancellation.isCancellation(error) {
                    complete(id: request.id, result: .failure(CancellationError()))
                } else if TranslationError.unableToIdentifyLanguage ~= error {
                    complete(id: request.id, result: .failure(TextTranslationFailure.unableToIdentifyLanguage))
                } else if let failure = error as? OperationFailure {
                    complete(id: request.id, result: .failure(failure))
                } else {
                    complete(id: request.id, result: .failure(OperationFailure(
                        category: .systemService, stage: "translation.apple",
                        message: AppText.format(.translationSystemFailed, error.localizedDescription), underlying: error)))
                }
            }
        }
    }

    private func remember(texts: [String], pair: LanguagePair, results: [String]) {
        let byteCount = (texts + results).reduce(0) { $0 + $1.utf8.count }
        guard byteCount <= 256_000 else { return }
        let key = CacheKey(pair: pair, texts: texts)
        cache.removeAll { $0.key == key }
        cache.append(CacheEntry(key: key, results: results, byteCount: byteCount))
        while cache.count > 16 || cache.reduce(0, { $0 + $1.byteCount }) > 256_000 {
            cache.removeFirst()
        }
    }
}
