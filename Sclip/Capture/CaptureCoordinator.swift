import AppKit

/// Turns capture intents (hotkeys, menu, toolbar choices) into screenshots, recordings and floating cards.
@MainActor
final class CaptureCoordinator {
    static let shared = CaptureCoordinator()
    let overlay = CaptureOverlayController()
    private var busy = false

    init() {
        ScreenRecorder.shared.onFinished = { url, scale in
            Task { @MainActor in
                guard let (poster, duration) = await CaptureItem.poster(for: url) else {
                    Toast.shared.error("录制已保存，但无法生成预览。"); return
                }
                let item = CaptureItem(video: url, poster: poster, duration: duration, scale: scale)
                item.exportsGIF = ScreenRecorder.shared.exportsGIF
                item.prepareGIF()
                ThumbnailStack.shared.add(item)
            }
        }
        ThumbnailStack.shared.onEdit = { item in
            ThumbnailStack.shared.setHidden(true, for: item)
            if item.kind == .video {
                VideoEditorWindowController.edit(item) { exported in
                    Task { @MainActor in
                        if let exported { await item.replaceVideo(with: exported) }
                        ThumbnailStack.shared.setHidden(false, for: item)
                    }
                }
            } else {
                EditorWindowController.edit(item, onDiscard: { ThumbnailStack.shared.discard(item) }) { edited in
                    if let edited { item.image = edited }
                    ThumbnailStack.shared.setHidden(false, for: item)
                }
            }
        }
    }

    // MARK: Entry points

    /// The all-in-one capture state with toolbar.
    func showHub(mode: CaptureMode = .screenshot) {
        if ScreenRecorder.shared.isRecording { ScreenRecorder.shared.stop(); return }
        guard !overlay.isActive, !busy else { return }
        Task {
            await overlay.begin(mode: mode, tool: .area) { result, frozen in
                guard let result else { return }
                let mode = self.overlay.mode, timer = self.overlay.timer
                Task { await self.handle(result, frozen: frozen, mode: mode, timer: timer) }
            }
        }
    }

    /// Straight to region selection on a frozen screen, without the toolbar. Clicking a window still captures it.
    func captureArea() {
        if ScreenRecorder.shared.isRecording { return }
        guard !overlay.isActive, !busy else { return }
        Task {
            await overlay.begin(mode: .screenshot, tool: .area, showToolbar: false, hint: "拖动框选截图区域 · 空格切换窗口 · Esc 取消") { result, frozen in
                guard let result else { return }
                Task { await self.handle(result, frozen: frozen, mode: .screenshot, timer: 0) }
            }
        }
    }

    /// Classic window capture: hover to highlight, click to capture.
    func pickWindow() {
        guard !overlay.isActive, !busy else { return }
        Task {
            await overlay.begin(mode: .screenshot, tool: .window, showToolbar: false, hint: "点击截取窗口或网页 · 空格切换区域 · Esc 取消") { result, frozen in
                guard let result else { return }
                Task { await self.handle(result, frozen: frozen, mode: .screenshot, timer: 0) }
            }
        }
    }

    /// Captures the frontmost window immediately, with its shadow and transparent corners.
    func captureFrontWindow() {
        guard !busy else { return }
        guard let target = ScreenCapturer.frontTarget() else { Toast.shared.error("没有找到可以截取的窗口。"); return }
        switch target {
        case .window(let window): Task { await captureWindow(window) }
        case .sheet(let sheet, let parent): Task { await captureSheet(sheet, parent: parent) }
        case .part(let window, let rect): Task { await captureWindowPart(window, rect: rect) }
        }
    }

    /// A sheet drawn inside its window: the window captured without shadow, cropped to the sheet.
    private func captureWindowPart(_ window: WindowInfo, rect: CGRect) async {
        busy = true
        defer { busy = false }
        do {
            let image = try await ScreenCapturer.captureWindow(window.id, shadow: false)
            let scale = CGFloat(image.width) / max(1, window.frame.width)
            // Window images are top-left based; AppKit frames are bottom-left based.
            let crop = CGRect(x: (rect.minX - window.frame.minX) * scale, y: (window.frame.maxY - rect.maxY) * scale,
                              width: rect.width * scale, height: rect.height * scale).integral
            guard let part = image.cropping(to: crop) else { deliver(image, scale: scale); return }
            deliver(part, scale: scale)
        } catch { Toast.shared.error(error.localizedDescription) }
    }

    /// Region picking for OCR and screenshot translation. Returns PNG data, or nil when cancelled.
    func pickRegionImage() async -> Data? {
        guard !overlay.isActive else { return nil }
        return await withCheckedContinuation { continuation in
            Task {
                await overlay.begin(mode: .screenshot, tool: .area, regionOnly: true, pickWindows: false, hint: "拖动框选要识别的文字 · Esc 取消") { result, frozen in
                    Task { @MainActor in
                        if let frozen { continuation.resume(returning: frozen.pngData()); return }
                        if case .region(let rect, _) = result, let image = try? await ScreenCapturer.captureRect(rect) {
                            continuation.resume(returning: image.pngData()); return
                        }
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }

    // MARK: Handling results

    private func handle(_ result: OverlayResult, frozen: CGImage?, mode: CaptureMode, timer: Int) async {
        busy = true
        defer { busy = false }
        let screen: NSScreen? = {
            switch result {
            case .region(_, let s), .screen(let s): return s
            case .window(let w): return NSScreen.screens.first { $0.frame.intersects(w.frame) }
            case .windowPart(let w, let rect): return NSScreen.screens.first { $0.frame.intersects(rect) } ?? NSScreen.screens.first { $0.frame.intersects(w.frame) }
            }
        }()
        if mode == .record {
            let gif = overlay.recordGIF, options = overlay.recordOptions
            if timer > 0, !(await Countdown.run(seconds: timer, on: screen)) { return }
            switch result {
            case .region(let rect, let screen): await ScreenRecorder.shared.start(.region(rect, screen), gif: gif, options: options)
            case .screen(let screen): await ScreenRecorder.shared.start(.display(screen), gif: gif, options: options)
            case .window(let window):
                let screen = NSScreen.screens.max { $0.frame.intersection(window.frame).area < $1.frame.intersection(window.frame).area } ?? NSScreen.main!
                await ScreenRecorder.shared.start(.app(window.pid, screen), gif: gif, options: options)
            case .windowPart(_, let rect):
                let screen = NSScreen.screens.max { $0.frame.intersection(rect).area < $1.frame.intersection(rect).area } ?? NSScreen.main!
                await ScreenRecorder.shared.start(.region(rect, screen), gif: gif, options: options)
            }
            return
        }
        if timer > 0 {
            if !(await Countdown.run(seconds: timer, on: screen)) { return }
        } else if let frozen, let screen {
            deliver(frozen, scale: screen.backingScaleFactor)
            return
        }
        // Live capture (timer, or freezing disabled). Let the overlay fade from the screen first.
        try? await Task.sleep(nanoseconds: 90_000_000)
        do {
            switch result {
            case .region(let rect, let screen):
                deliver(try await ScreenCapturer.captureRect(rect), scale: screen.backingScaleFactor)
            case .screen(let screen):
                deliver(try await ScreenCapturer.captureDisplay(screen), scale: screen.backingScaleFactor)
            case .window(let window):
                busy = false
                await captureWindow(window)
            case .windowPart(let window, let rect):
                busy = false
                await captureWindowPart(window, rect: rect)
            }
        } catch { Toast.shared.error(error.localizedDescription) }
    }

    private func captureWindow(_ window: WindowInfo) async {
        if window.kind == .normal, let parent = ScreenCapturer.sheetParent(of: window, in: ScreenCapturer.windows()) {
            await captureSheet(window, parent: parent)
            return
        }
        busy = true
        defer { busy = false }
        do {
            let screen = NSScreen.screens.max { $0.frame.intersection(window.frame).area < $1.frame.intersection(window.frame).area } ?? NSScreen.main!
            let image: CGImage
            switch window.kind {
            case .menubar:
                image = try await ScreenCapturer.captureMenubar(frame: window.frame, on: screen)
            case .dock:
                image = try await ScreenCapturer.captureVibrantWindow(window.id, shadow: false, trimTransparent: true)
            case .popover, .normal:
                image = try await ScreenCapturer.captureWindow(window.id, shadow: Preferences.shared.windowShadow)
            }
            deliver(image, scale: screen.backingScaleFactor)
        } catch { Toast.shared.error(error.localizedDescription) }
    }

    /// A sheet alone, without the window it is attached to.
    private func captureSheet(_ sheet: WindowInfo, parent: WindowInfo) async {
        busy = true
        defer { busy = false }
        do {
            let image = try await ScreenCapturer.captureSheet(sheet, parent: parent)
            deliver(image, scale: CGFloat(image.width) / max(1, sheet.frame.width))
        } catch { Toast.shared.error(error.localizedDescription) }
    }

    func deliver(_ image: CGImage, scale: CGFloat) {
        let preferences = Preferences.shared
        if preferences.captureSound { Sound.shutter() }
        let item = CaptureItem(image: image, scale: scale)
        if preferences.copyAfterCapture { item.copy() }
        ThumbnailStack.shared.add(item)
    }
}
