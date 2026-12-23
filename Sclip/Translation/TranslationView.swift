import SwiftUI

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Translation popup: a plain glass panel with a soft input well and result cards per service.
struct TranslationView: View {
    @ObservedObject var model: TranslationModel
    @ObservedObject var preferences: Preferences
    var onSettings: () -> Void
    var onSearch: () -> Void
    var onHeight: (CGFloat) -> Void
    @State private var copied: TranslationProvider?
    @State private var toast: String?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var editorHeight: CGFloat = 64
    static let headerHeight: CGFloat = 44
    static let grabberHeight: CGFloat = 14

    @State private var scrollEdges = ScrollEdges(top: false, bottom: false)
    struct ScrollEdges: Equatable { var top: Bool; var bottom: Bool }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: Self.grabberHeight)
            header
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    inputCard
                    if let notice = model.notice {
                        Label(notice, systemImage: "info.circle")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
                    }
                    ForEach(preferences.enabledProviders) { provider in
                        if model.results[provider] != nil || (model.isCollapsed(provider) && model.translatedQuery != nil) {
                            resultCard(provider)
                                .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .background(GeometryReader { Color.clear.preference(key: ContentHeightKey.self, value: $0.size.height) })
            }
            .onPreferenceChange(ContentHeightKey.self) { height in onHeight(height + Self.headerHeight + Self.grabberHeight + 14) }
            // Scrolled content fades out under the header instead of being cut off at a hard line;
            // the bottom edge fades too while there is more below.
            .onScrollGeometryChange(for: ScrollEdges.self) { geometry in
                ScrollEdges(top: geometry.contentOffset.y > 1,
                            bottom: geometry.contentOffset.y + geometry.containerSize.height < geometry.contentSize.height - 1)
            } action: { _, edges in scrollEdges = edges }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: scrollEdges.top ? 18 : 0)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: scrollEdges.bottom ? 18 : 0)
                }
                .animation(.easeOut(duration: 0.15), value: scrollEdges)
            }
        }
        .overlay(alignment: .top) { dragBar }
        .glassSurface(cornerRadius: 22)
        .overlay(alignment: .bottom) { toastView }
        // Keyed on each card's phase, not its text: streamed pieces must not restart the spring every time.
        .animation(Design.springy, value: resultPhases)
        .animation(Design.springy, value: preferences.collapsedProviders)
        .ignoresSafeArea()
    }

    // MARK: Header

    /// Drag bar: move the window by hand (it still opens at the mouse next time). The grab zone reaches below the
    /// little bar, because the window's top few points belong to its resize edge.
    private var dragBar: some View {
        ZStack(alignment: .top) {
            WindowDragArea()
            Capsule().fill(Color.primary.opacity(0.22)).frame(width: 38, height: 5)
                .padding(.top, (Self.grabberHeight - 5) / 2 + 1)
                .allowsHitTesting(false)
        }
        .frame(width: 140, height: Self.grabberHeight + 6)
        .help("拖动以移动")
    }

    /// Side buttons on the edges; the language switcher centered on the whole window, whatever the buttons' widths.
    private var header: some View {
        ZStack {
            WindowDragArea()
            HStack(spacing: 6) {
                IconButton(symbol: model.pinned ? "pin.fill" : "pin", help: "固定窗口", active: model.pinned, size: 26) { model.pinned.toggle() }
                Spacer(minLength: 0)
                IconButton(symbol: "magnifyingglass", help: "用 Google 搜索原文", size: 26, action: onSearch)
                    .disabled(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                IconButton(symbol: "gearshape", help: "设置 ⌘,", size: 26, action: onSettings)
            }
            languageBar
        }
        .padding(.horizontal, 10)
        .frame(height: Self.headerHeight)
    }

    private var languageBar: some View {
        HStack(spacing: 6) {
            languageMenu(source: true)
            Button { model.swap() } label: {
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 11, weight: .semibold))
                    .frame(width: 30, height: 26)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).help("交换语言")
            languageMenu(source: false)
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .fixedSize()
    }

    private func languageMenu(source: Bool) -> some View {
        let current = source ? model.source : model.target
        let title: String = {
            if source && current == .auto && model.detected != .auto { return model.detected.name }
            if !source && current == .auto { return model.translatedQuery == nil ? "自动" : model.resolvedTarget.name }
            return current.name
        }()
        return Menu {
            ForEach(Language.allCases) { language in
                Button(language == .auto ? (source ? "自动识别" : "自动选择") : language.name) { model.setLanguage(language, source: source) }
            }
        } label: {
            HStack(spacing: 3) {
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10).frame(height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    // MARK: Input

    private var inputCard: some View {
        VStack(spacing: 0) {
            QueryEditor(text: $model.input) { model.translate() }
                .frame(height: inputHeight)
            HStack(spacing: 8) {
                if model.ocrBusy {
                    ProgressView().controlSize(.mini)
                    Text("本地识别中…").font(.system(size: 11)).foregroundStyle(.secondary)
                    Button("取消") { model.cancelOCR() }.buttonStyle(.borderless).font(.system(size: 11))
                } else if !model.input.isEmpty {
                    Text("\(model.input.count) 字").font(.system(size: 10.5)).foregroundStyle(.tertiary).monospacedDigit()
                }
                Spacer(minLength: 0)
                if !model.input.isEmpty {
                    IconButton(symbol: "xmark", help: "清空", size: 22) { model.input = "" }
                }
                Button { model.translate() } label: {
                    Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.accentColor))
                        .shadow(color: Color.accentColor.opacity(0.45), radius: 4, y: 1)
                }
                .buttonStyle(.plain).help("翻译（回车）")
                .disabled(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            }
            .padding(.horizontal, 10).padding(.bottom, 8).frame(height: 32)
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .textBackgroundColor).opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }

    private var inputHeight: CGFloat {
        let lines = max(1, model.input.split(separator: "\n", omittingEmptySubsequences: false).count + model.input.count / 38)
        return min(130, max(52, CGFloat(lines) * 19 + 18))
    }

    // MARK: Results

    private func resultCard(_ provider: TranslationProvider) -> some View {
        let state = model.results[provider]
        let collapsed = model.isCollapsed(provider)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { model.toggleCollapsed(provider) } label: {
                    HStack(spacing: 7) {
                        Image(provider.rawValue).resizable().scaledToFit().frame(width: 15, height: 15)
                            .padding(3)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.9)))
                            .shadow(color: .black.opacity(0.08), radius: 1, y: 0.5)
                        Text(provider.rawValue).font(.system(size: 12, weight: .semibold))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(collapsed ? -90 : 0))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Spacer()
                switch state {
                case .loading, .streaming: ProgressView().controlSize(.mini)
                default: EmptyView()
                }
                if case .success(let text) = state {
                    Button { copyResult(text, from: provider) } label: {
                        ZStack {
                            if copied == provider {
                                Image(systemName: "checkmark").foregroundStyle(.green).transition(.scale(scale: 0.3).combined(with: .opacity))
                            } else {
                                Image(systemName: "doc.on.doc").transition(.scale(scale: 0.6).combined(with: .opacity))
                            }
                        }
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 24, height: 22)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }.buttonStyle(.plain).help("复制译文")
                }
            }
            .padding(.horizontal, 10).frame(height: 36)

            if !collapsed, let state {
                Group {
                    switch state {
                    case .loading: ShimmerLines()
                    case .streaming(let text), .success(let text):
                        MarkdownText(text)
                    case .failure(let message):
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12)).foregroundStyle(.orange).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12).padding(.top, 2)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .textBackgroundColor).opacity(collapsed ? 0.25 : 0.5))
        )
        .overlay(alignment: .leading) {
            Capsule().fill(accent(provider)).frame(width: 3, height: collapsed ? 14 : 22).padding(.leading, 1).offset(y: collapsed ? 0 : -1)
                .frame(maxHeight: .infinity, alignment: .top).padding(.top, collapsed ? 11 : 7)
        }
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
    }

    private func accent(_ provider: TranslationProvider) -> Color { .accentColor }

    private var resultPhases: [TranslationProvider: Int] {
        model.results.mapValues { state in
            switch state {
            case .loading: 0
            case .streaming: 1
            case .success: 2
            case .failure: 3
            }
        }
    }

    @ViewBuilder private var toastView: some View {
        if let toast {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(toast)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .glassSurface(cornerRadius: 16)
            .padding(.bottom, 14)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .allowsHitTesting(false)
        }
    }

    private func copyResult(_ text: String, from provider: TranslationProvider) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation(.spring(response: 0.32, dampingFraction: 0.62)) {
            copied = provider
            toast = "已复制 \(provider.rawValue) 译文"
        }
        feedbackTask?.cancel()
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { copied = nil; toast = nil }
        }
    }
}

/// Animated placeholder while a service is translating.
private struct ShimmerLines: View {
    @State private var phase: CGFloat = -1
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach([1.0, 0.86, 0.6], id: \.self) { width in
                GeometryReader { geometry in
                    Capsule().fill(Color.primary.opacity(0.07))
                        .overlay(
                            LinearGradient(colors: [.clear, Color.primary.opacity(0.10), .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: geometry.size.width * 0.5)
                                .offset(x: phase * geometry.size.width)
                        )
                        .clipShape(Capsule())
                        .frame(width: geometry.size.width * width)
                }
                .frame(height: 10)
            }
        }
        .padding(.vertical, 4)
        .onAppear { withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = 1.5 } }
    }
}
