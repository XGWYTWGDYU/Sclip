import AppKit
import Combine

enum TranslationState: Equatable {
    case loading
    /// Partial text while an AI service is still writing.
    case streaming(String)
    case success(String)
    case failure(String)
}

@MainActor
final class TranslationModel: ObservableObject {
    @Published var input = "" {
        didSet {
            if oldValue != input {
                translationTask?.cancel()
                results = [:]
                translatedQuery = nil
            }
        }
    }
    @Published var source: Language = .auto
    @Published var target: Language = .auto
    @Published var detected: Language = .auto
    @Published var resolvedTarget: Language = .zhHans
    @Published var results: [TranslationProvider: TranslationState] = [:]
    @Published var ocrBusy = false
    @Published var notice: String?
    @Published var pinned = false
    var onVisibility: ((Bool) -> Void)?
    var onOCRResult: ((OCRText) -> Void)?
    let preferences: Preferences
    /// The query the current results belong to; kept in memory so reopening the window restores them.
    private(set) var translatedQuery: String?
    private var translationTask: Task<Void, Never>?
    private var providerTasks: [TranslationProvider: Task<Void, Never>] = [:]
    private var ocrTask: Task<Void, Never>?
    private var ocrGeneration = UUID()

    init(preferences: Preferences) { self.preferences = preferences }

    func isCollapsed(_ provider: TranslationProvider) -> Bool { preferences.collapsedProviders.contains(provider) }

    /// Collapsing is remembered. A collapsed service is not queried, which saves paid API calls;
    /// expanding it translates the current text with that service only.
    func toggleCollapsed(_ provider: TranslationProvider) {
        if isCollapsed(provider) {
            preferences.collapsedProviders.remove(provider)
            if translatedQuery != nil, results[provider] == nil { translate(only: provider) }
        } else {
            preferences.collapsedProviders.insert(provider)
            providerTasks[provider]?.cancel()
            switch results[provider] {
            case .loading, .streaming: results[provider] = nil
            default: break
            }
        }
    }

    func translate(_ text: String? = nil) {
        if let text { input = text }
        translationTask?.cancel()
        providerTasks.values.forEach { $0.cancel() }
        providerTasks.removeAll()
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        notice = nil
        detected = source == .auto ? Language.detect(query) : source
        resolvedTarget = target == .auto ? Language.target(source: detected, primary: preferences.primary, secondary: preferences.secondary) : target
        translatedQuery = query
        let providers = preferences.enabledProviders.filter { !isCollapsed($0) }
        results = Dictionary(uniqueKeysWithValues: providers.map { ($0, TranslationState.loading) })
        if preferences.enabledProviders.isEmpty { notice = "请在设置中启用至少一个翻译服务。"; return }
        translationTask = Task {
            await withTaskGroup(of: Void.self) { group in
                for provider in providers {
                    group.addTask { @MainActor in await self.run(provider, query: query) }
                }
            }
        }
    }

    private func translate(only provider: TranslationProvider) {
        guard let query = translatedQuery else { return }
        results[provider] = .loading
        providerTasks[provider]?.cancel()
        providerTasks[provider] = Task { await self.run(provider, query: query) }
    }

    private func run(_ provider: TranslationProvider, query: String) async {
        let from = source
        let automaticTarget = target == .auto
        let primary = preferences.primary, secondary = preferences.secondary
        let destination = automaticTarget ? Language.target(source: from == .auto ? Language.detect(query) : from, primary: primary, secondary: secondary) : target
        let config = preferences.configuration(provider)
        let key = CredentialStore.read(provider.rawValue)
        do {
            let service = TranslationService()
            var actualTarget = destination
            var result = try await service.translate(query, from: from, to: actualTarget, provider: provider, configuration: config, key: key) { partial in
                guard !Task.isCancelled, self.translatedQuery == query else { return }
                self.results[provider] = .streaming(partial)
            }
            // The provider can detect short/ambiguous text more reliably than NaturalLanguage.
            if automaticTarget, from == .auto, let actualSource = result.detectedSource, actualSource.sameBase(as: destination) {
                actualTarget = Language.target(source: actualSource, primary: primary, secondary: secondary)
                if actualTarget != destination {
                    result = try await service.translate(query, from: actualSource, to: actualTarget, provider: provider, configuration: config, key: key)
                }
            }
            guard !Task.isCancelled, translatedQuery == query else { return }
            results[provider] = .success(result.text)
            let sourceLanguage = from == .auto ? (result.detectedSource ?? detected) : from
            ClipboardStore.shared.recordTranslation(query: query, languages: "\(sourceLanguage.name) → \(actualTarget.name)", provider: provider.rawValue, text: result.text)
            if from == .auto, let actualSource = result.detectedSource { detected = actualSource }
            resolvedTarget = actualTarget
        } catch {
            guard !Task.isCancelled, translatedQuery == query else { return }
            results[provider] = .failure(error.localizedDescription)
        }
    }

    /// Changing a language re-translates once; views must not also observe source/target and translate again.
    func setLanguage(_ language: Language, source isSource: Bool) {
        if isSource { guard source != language else { return }; source = language }
        else { guard target != language else { return }; target = language }
        if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { translate() }
    }

    func swap() {
        let previousSource = source == .auto ? detected : source
        source = target == .auto ? resolvedTarget : target
        target = previousSource == .auto ? preferences.secondary : previousSource
        translate()
    }

    func recognize(data: Data, copyOnly: Bool = false) {
        ocrTask?.cancel()
        let generation = UUID()
        ocrGeneration = generation
        ocrBusy = true
        notice = nil
        ocrTask = Task {
            defer { if self.ocrGeneration == generation { self.ocrBusy = false } }
            do {
                let result = try await TextRecognizer.recognize(data)
                try Task.checkCancellation()
                if copyOnly {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.text, forType: .string)
                    self.onOCRResult?(result)
                } else {
                    self.input = result.text
                    self.translate()
                    self.onVisibility?(true)
                }
            } catch {
                guard !Task.isCancelled else { return }
                if copyOnly { Toast.shared.error(error.localizedDescription); return }
                self.notice = error.localizedDescription
                self.onVisibility?(true)
            }
        }
    }

    func cancelOCR() {
        ocrTask?.cancel()
        ocrGeneration = UUID()
        ocrBusy = false
    }
}
