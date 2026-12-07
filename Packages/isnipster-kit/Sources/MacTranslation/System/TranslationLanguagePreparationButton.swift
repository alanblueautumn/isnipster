import Foundation
import MacShared
import SwiftUI
import iSnipsterCore

/// 设置页使用独立系统会话，语言包下载提示附着于当前可见窗口。
@MainActor
public struct TranslationLanguagePreparationButton: View {
    private struct Preparation: Hashable {
        let id = UUID()
        let source: String
        let target: String
    }

    private let sourceLanguage: String
    private let targetLanguage: String
    @State private var client = AppleTranslationClient()
    @State private var request: Preparation?
    @State private var message: String?

    public init(sourceLanguage: String, targetLanguage: String) {
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
    }

    public var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                if request != nil {
                    ProgressView().controlSize(.small)
                    Button(AppText.text("取消")) {
                        client.cancelPendingTranslation()
                        request = nil
                    }
                } else {
                    Button(AppText.text("准备语言")) {
                        message = nil
                        request = Preparation(source: sourceLanguage, target: targetLanguage)
                    }
                    .disabled(sourceLanguage == "auto" || sourceLanguage == targetLanguage)
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .appleTranslationHost(client)
        .task(id: request) {
            guard let current = request else { return }
            do {
                try await client.prepareLanguages(source: current.source, target: current.target)
                try Task.checkCancellation()
                guard request?.id == current.id else { return }
                message = AppText.text("语言已准备好")
            } catch {
                guard !Task.isCancelled, request?.id == current.id else { return }
                message = error.localizedDescription
            }
            if request?.id == current.id { request = nil }
        }
        .onChange(of: sourceLanguage) { reset() }
        .onChange(of: targetLanguage) { reset() }
        .onDisappear { reset() }
    }

    private func reset() {
        client.cancelPendingTranslation()
        request = nil
        message = nil
    }
}
