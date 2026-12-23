import AppKit
import SwiftUI
import Combine

/// Owns the translation popup: input, selection and screenshot translation, and OCR-to-clipboard.
@MainActor
final class TranslationController: NSObject, NSWindowDelegate {
    static let shared = TranslationController()
    let model = TranslationModel(preferences: .shared)
    private var panel: TranslationPanel?
    private var monitors: [Any] = []
    private var sourceObservation: NSObjectProtocol?
    private var sourceApplication: NSRunningApplication?
    private var selectionTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var contentHeight: CGFloat = 180
    var onSettings: (() -> Void)?

    func start() {
        sourceApplication = NSWorkspace.shared.frontmostApplication
        sourceObservation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.sourceApplication = app }
        }
        model.onVisibility = { [weak self] show in if show { self?.showPanel() } }
        model.onOCRResult = { result in
            Toast.shared.show("已复制识别的文字", symbol: "text.viewfinder", tint: .blue)
        }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        if let sourceObservation { NSWorkspace.shared.notificationCenter.removeObserver(sourceObservation) }
        selectionTask?.cancel()
        captureTask?.cancel()
        model.cancelOCR()
    }

    // MARK: Actions

    /// Input translation keeps the last query and results, so reopening shows what was translated before.
    func openInput() { showPanel(at: NSEvent.mouseLocation) }

    /// Translates `text` again in the popup, e.g. from the translation history.
    func translate(_ text: String) {
        model.translate(text)
        showPanel(at: NSEvent.mouseLocation)
    }

    func translateSelection() {
        let anchor = NSEvent.mouseLocation
        let frontmost = NSWorkspace.shared.frontmostApplication
        let source = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? sourceApplication : frontmost
        selectionTask?.cancel()
        model.cancelOCR()
        guard AXIsProcessTrusted() else {
            SelectionReader.requestPermission()
            model.notice = "划词翻译需要辅助功能权限。授权后请再次触发。"
            showPanel(at: anchor)
            return
        }
        selectionTask = Task {
            if let source, NSWorkspace.shared.frontmostApplication?.processIdentifier != source.processIdentifier {
                source.activate()
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            guard !Task.isCancelled else { return }
            let text = await SelectionReader.read(from: source, allowCopy: true)
            guard !Task.isCancelled else { return }
            if let text { model.translate(text) } else { model.notice = "未能读取选中的文字。请确认选区，或使用截图翻译。" }
            showPanel(at: anchor)
        }
    }

    func screenshotTranslate(copyOnly: Bool = false) {
        guard captureTask == nil else { return }
        selectionTask?.cancel()
        model.cancelOCR()
        // The panel stays where it is; it is part of the frozen screen like any other window.
        captureTask = Task {
            defer { captureTask = nil }
            guard let data = await CaptureCoordinator.shared.pickRegionImage() else { return }
            if !copyOnly { model.input = ""; model.detected = .auto }
            model.recognize(data: data, copyOnly: copyOnly)
            if !copyOnly { showPanel(at: NSEvent.mouseLocation) }
        }
    }

    // MARK: Panel

    private func createPanel() {
        let window = TranslationPanel()
        panel = window
        window.title = "Sclip 翻译"
        window.delegate = self
        let view = TranslationView(model: model, preferences: .shared,
                                   onSettings: { [weak self] in self?.panel?.orderOut(nil); self?.onSettings?() },
                                   onSearch: { [weak self] in self?.search() },
                                   onHeight: { [weak self] height in self?.contentHeight = height; self?.resize() })
        let hosting = ClearHostingView(rootView: view)
        hosting.sizingOptions = []
        // Clip to the panel's rounded shape so no square backdrop (or square shadow) shows at the corners.
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = 22
        hosting.layer?.cornerCurve = .continuous
        hosting.layer?.masksToBounds = true
        window.contentView = hosting
        window.center()
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissIfUnpinned() }
        }) { monitors.append(monitor) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            // Clicks in the capture overlay or its toolbar don't count as "clicking elsewhere".
            let captureUI = event.window is OverlayWindow || (event.window?.level.rawValue ?? 0) >= NSWindow.Level.screenSaver.rawValue
            if event.window !== self?.panel, !captureUI, !(event.window is NSPanel && event.window?.className.contains("Menu") == true) { self?.dismissIfUnpinned() }
            return event
        }) { monitors.append(local) }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self, weak window] event in
            let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
            if window?.isKeyWindow == true, modifiers == .command, event.keyCode == 43 {
                self?.panel?.orderOut(nil)
                self?.onSettings?()
                return nil
            }
            return event
        }) { monitors.append(keys) }
    }

    private func dismissIfUnpinned() {
        if !model.pinned { panel?.orderOut(nil) }
    }

    private func showPanel(at anchor: NSPoint? = nil, activate: Bool = true) {
        if panel == nil { createPanel() }
        guard let panel else { return }
        let location = anchor ?? (panel.isVisible ? NSPoint(x: panel.frame.midX, y: panel.frame.midY) : NSEvent.mouseLocation)
        let screen = NSScreen.containing(location)
        guard let bounds = screen?.visibleFrame else { return }
        resize(in: bounds)
        panel.present(at: anchor ?? (panel.isVisible ? nil : location), in: bounds, activate: activate)
        if activate, let editor = findEditor(panel.contentView) { panel.makeFirstResponder(editor) }
    }

    private func findEditor(_ view: NSView?) -> NSTextView? {
        if let editor = view as? NSTextView { return editor }
        for child in view?.subviews ?? [] { if let editor = findEditor(child) { return editor } }
        return nil
    }

    private func resize(in visibleFrame: NSRect? = nil) {
        guard let panel else { return }
        let bounds = visibleFrame ?? (panel.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let height = min(bounds.height * 0.78, max(150, ceil(contentHeight)))
        guard abs(panel.frame.height - height) > 1 else { return }
        panel.setFrame(PopupPlacement.frame(size: NSSize(width: panel.frame.width, height: height), anchor: panel.placementAnchor, current: panel.frame, visibleFrame: bounds), display: true)
    }

    private func search() {
        if let url = GoogleSearch.url(for: model.input) { NSWorkspace.shared.open(url) }
    }
}

enum GoogleSearch {
    static func url(for input: String) -> URL? {
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var url = URLComponents(string: "https://www.google.com/search")!
        url.queryItems = [URLQueryItem(name: "q", value: input)]
        return url.url
    }
}
