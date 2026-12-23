import AppKit
import SwiftUI
import WebKit

@MainActor
final class LensResultModel: ObservableObject {
    @Published var payload: LensUploadPayload?
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var currentURL: URL?
    /// The Google Lens `/search?vsrid=...` URL for the current cropped photo, used for Multisearch follow-ups.
    @Published var lensResultURL: URL?
    @Published var followUpText = ""
    @Published var aiMode = false
    @Published var pendingFollowUp: String?
    @Published var errorMessage: String?

    weak var webView: WKWebView?

    func search(_ image: CGImage, viewport: CGSize) {
        errorMessage = nil
        currentURL = nil
        lensResultURL = nil
        followUpText = ""
        pendingFollowUp = nil
        progress = 0.08
        isLoading = true
        guard let built = LensService.makeUploadPayload(for: image, viewport: viewport) else {
            isLoading = false
            errorMessage = "图片编码失败，请重试。"
            return
        }
        payload = built
    }

    func noteURL(_ url: URL) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        currentURL = url
        if LensService.isLensResultURL(url) {
            if lensResultURL == nil {
                lensResultURL = url
            }
            if let queued = pendingFollowUp {
                pendingFollowUp = nil
                loadMultisearch(text: queued, baseURL: url)
            }
        }
    }

    func submitFollowUp() {
        let trimmed = followUpText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let base = (currentURL.flatMap { LensService.isLensResultURL($0) ? $0 : nil }) ?? lensResultURL {
            loadMultisearch(text: trimmed, baseURL: base)
        } else {
            // Initial image upload is still in flight; queue and submit automatically once vsrid arrives.
            pendingFollowUp = trimmed
        }
    }

    private func loadMultisearch(text: String, baseURL: URL) {
        guard let url = LensService.multisearchURL(from: baseURL, text: text, aiMode: aiMode) else { return }
        errorMessage = nil
        isLoading = true
        progress = 0.15
        webView?.load(URLRequest(url: url))
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    func reload() {
        errorMessage = nil
        if let webView, webView.url != nil, webView.url?.absoluteString != "about:blank" {
            webView.reload()
        } else if let payload {
            self.payload = LensUploadPayload(html: payload.html, baseURL: payload.baseURL, thumbnail: payload.thumbnail, pixelSize: payload.pixelSize)
        }
    }

    func openInBrowser() {
        guard let url = currentURL, url.scheme == "http" || url.scheme == "https" else {
            Toast.shared.show("页面尚未加载完成", symbol: "clock", tint: .secondary)
            return
        }
        NSWorkspace.shared.open(url)
    }
}

/// Movable, resizable floating panel displaying Google Lens results inside a WKWebView.
@MainActor
final class LensResultPanelController {
    static let shared = LensResultPanelController()
    private let model = LensResultModel()
    private var panel: LensPanel?

    private let defaultSize = NSSize(width: 440, height: 680)

    func show(image: CGImage, near selectionRect: CGRect, on screen: NSScreen) {
        let panel = ensurePanel()
        let size = panel.frame.size.width >= 360 ? panel.frame.size : defaultSize
        let frame = placementFrame(size: size, near: selectionRect, visibleFrame: screen.visibleFrame)
        panel.setFrame(frame, display: true)
        model.search(image, viewport: CGSize(width: size.width, height: max(300, size.height - 96)))
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> LensPanel {
        if let panel { return panel }
        let created = LensPanel(contentRect: NSRect(origin: .zero, size: defaultSize))
        created.contentView = ClearHostingView(rootView: LensResultView(model: model, onClose: { [weak self] in self?.close() }))
        panel = created
        return created
    }

    /// Places the panel to the right of the selection if there is room, otherwise to the left, clamped to the visible screen.
    private func placementFrame(size: NSSize, near selection: CGRect, visibleFrame: NSRect) -> NSRect {
        let margin: CGFloat = 14
        let width = min(size.width, visibleFrame.width - margin * 2)
        let height = min(size.height, visibleFrame.height - margin * 2)

        var x = selection.maxX + margin
        if x + width > visibleFrame.maxX - margin {
            let leftCandidate = selection.minX - margin - width
            if leftCandidate >= visibleFrame.minX + margin {
                x = leftCandidate
            } else {
                x = visibleFrame.maxX - margin - width
            }
        }
        var y = selection.midY - height / 2
        y = max(visibleFrame.minY + margin, min(visibleFrame.maxY - margin - height, y))
        return NSRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }
}

final class LensPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 360, height: 440)
        collectionBehavior = [.ignoresCycle, .canJoinAllSpaces, .fullScreenAuxiliary]
        level = TranslationPanel.panelLevel
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { orderOut(sender) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == .command && key == "w" { orderOut(nil); return true }
        if super.performKeyEquivalent(with: event) { return true }
        if let action = TranslationPanel.editingAction(for: event) {
            return (firstResponder ?? self).tryToPerform(action, with: self)
        }
        return false
    }
}

// MARK: - SwiftUI Content

private struct LensResultView: View {
    @ObservedObject var model: LensResultModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            multisearchBar
            ZStack(alignment: .top) {
                LensWebView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(model.errorMessage == nil ? 1 : 0)

                if let error = model.errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 28, weight: .regular))
                            .foregroundStyle(.secondary)
                        Text(error)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button("重试") { model.reload() }
                            .glassButton(prominent: true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                }

                if model.isLoading {
                    ProgressView(value: max(0.08, min(1, model.progress)))
                        .progressViewStyle(.linear)
                        .tint(Design.accent)
                        .scaleEffect(x: 1, y: 0.65, anchor: .top)
                }
            }
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16, style: .continuous))
        }
        .glassSurface(cornerRadius: 16)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Google Lens")
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                IconButton(symbol: "chevron.left", help: "后退", size: 26) { model.goBack() }
                    .disabled(!model.canGoBack)
                    .opacity(model.canGoBack ? 1 : 0.35)
                IconButton(symbol: "chevron.right", help: "前进", size: 26) { model.goForward() }
                    .disabled(!model.canGoForward)
                    .opacity(model.canGoForward ? 1 : 0.35)
                IconButton(symbol: "arrow.clockwise", help: "刷新", size: 26) { model.reload() }
                IconButton(symbol: "safari", help: "在浏览器中打开", size: 26) { model.openInBrowser() }
                IconButton(symbol: "xmark", help: "关闭 (Esc)", size: 26) { onClose() }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(WindowDragArea())
    }

    /// Google Multisearch bar: cropped photo thumbnail + text input to refine/ask about the photo.
    private var multisearchBar: some View {
        let canSend = !model.followUpText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 4) {
            HStack(spacing: 8) {
                if let thumbnail = model.payload?.thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 26, height: 26)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                        )
                }

                TextField("为图片补充搜索文字或问题…", text: $model.followUpText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .onSubmit { model.submitFollowUp() }

                if !model.followUpText.isEmpty {
                    Button {
                        model.followUpText = ""
                        model.pendingFollowUp = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help("清空")
                }

                Button {
                    model.aiMode.toggle()
                    if canSend && model.lensResultURL != nil { model.submitFollowUp() }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                        Text("AI")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .foregroundStyle(model.aiMode ? Color.white : Color.secondary)
                    .background(
                        Capsule().fill(model.aiMode ? Color.accentColor : Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
                .help(model.aiMode ? "已开启 AI 模式搜索" : "切换到 AI 模式搜索")

                Button { model.submitFollowUp() } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(canSend ? Design.accent : Color.secondary.opacity(0.35))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("结合图片搜索 (Return)")
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
            )

            if model.pendingFollowUp != nil {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text("等待图片上传完成后自动补充搜索…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .overlay(alignment: .bottom) { Divider().opacity(0.4) }
    }
}

// MARK: - WKWebView Bridge

private struct LensWebView: NSViewRepresentable {
    @ObservedObject var model: LensResultModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController.addUserScript(LensService.makeDeclutterScript())
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = LensService.mobileUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.observe(webView)
        model.webView = webView
        if let payload = model.payload {
            context.coordinator.load(payload, in: webView)
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if let payload = model.payload {
            context.coordinator.load(payload, in: webView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let model: LensResultModel
        private var lastPayloadID: UUID?
        private var observations: [NSKeyValueObservation] = []

        init(model: LensResultModel) {
            self.model = model
        }

        func observe(_ webView: WKWebView) {
            observations = [
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                    MainActor.assumeIsolated { self?.model.progress = view.estimatedProgress }
                },
                webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                    MainActor.assumeIsolated { self?.model.canGoBack = view.canGoBack }
                },
                webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                    MainActor.assumeIsolated { self?.model.canGoForward = view.canGoForward }
                },
                webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                    MainActor.assumeIsolated {
                        if let url = view.url { self?.model.noteURL(url) }
                    }
                }
            ]
        }

        func load(_ payload: LensUploadPayload, in webView: WKWebView) {
            guard lastPayloadID != payload.id else { return }
            lastPayloadID = payload.id
            webView.stopLoading()
            webView.loadHTMLString(payload.html, baseURL: payload.baseURL)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            model.isLoading = true
            model.errorMessage = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            model.isLoading = false
            model.progress = 1
            if let url = webView.url { model.noteURL(url) }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
            }
            return nil
        }

        private func handleError(_ error: Error) {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
            if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
            model.isLoading = false
            model.errorMessage = "图像搜索网络连接失败：\(error.localizedDescription)"
        }
    }
}
