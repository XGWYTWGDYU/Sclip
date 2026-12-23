import AppKit
import SwiftUI
import ScreenCaptureKit

/// Scrolling ("long") screenshots: pick an area, then scroll it — by hand or with auto-scroll — while
/// frames are stitched live. A preview beside the area shows the result as it grows.
@MainActor
final class ScrollCaptureController: NSObject, ObservableObject {
    static let shared = ScrollCaptureController()

    @Published private(set) var pixelHeight = 0
    @Published private(set) var pixelWidth = 0
    @Published private(set) var preview: NSImage?
    @Published private(set) var autoScrolling = false
    @Published private(set) var tip: String?

    private var region: CGRect = .zero
    private var screen: NSScreen?
    private var stream: SCStream?
    private var stitcher = ScrollStitcher() { didSet { activeStitcher = stitcher } }
    /// The same stitcher, read on the capture queue.
    nonisolated(unsafe) private var activeStitcher: ScrollStitcher?
    private let queue = DispatchQueue(label: "app.sclip.scroll-capture", qos: .userInitiated)
    private var frameWindow: NSWindow?
    private var toolbar: FloatingPanel?
    private var previewPanel: FloatingPanel?
    private var monitors: [Any] = []
    private var autoTimer: Timer?
    private var stillFrames = 0
    private var lastPreview = Date.distantPast
    private var finishing = false

    var isActive: Bool { stream != nil }

    // MARK: Flow

    func start() {
        guard !isActive, !CaptureCoordinator.shared.overlay.isActive else { return }
        Task {
            await CaptureCoordinator.shared.overlay.begin(mode: .screenshot, tool: .area, regionOnly: true, pickWindows: false,
                                                          hint: "拖动框选要滚动截取的区域 · Esc 取消") { [weak self] result, _ in
                guard let self, case .region(let rect, let screen) = result, rect.width >= 40, rect.height >= 40 else { return }
                Task { @MainActor in await self.begin(rect.integral, on: screen) }
            }
        }
    }

    private func begin(_ rect: CGRect, on screen: NSScreen) async {
        region = rect
        self.screen = screen
        stitcher = ScrollStitcher(maxHeight: 30_000)
        pixelWidth = Int(rect.width * screen.backingScaleFactor)
        pixelHeight = Int(rect.height * screen.backingScaleFactor)
        preview = nil
        tip = "在框内滚动，或点「自动滚动」"
        stillFrames = 0
        finishing = false
        do {
            try await startStream()
        } catch {
            Toast.shared.error("无法开始长截图：\(error.localizedDescription)")
            return
        }
        showChrome()
        installMonitors()
    }

    func finish() {
        guard isActive, !finishing else { return }
        finishing = true
        let stitcher = self.stitcher
        let scale = screen?.backingScaleFactor ?? 2
        teardown()
        queue.async {
            let image = stitcher.compose()
            DispatchQueue.main.async {
                guard let image else { Toast.shared.error("长截图失败。"); return }
                CaptureCoordinator.shared.deliver(image, scale: scale)
            }
        }
    }

    func cancel() {
        guard isActive else { return }
        teardown()
    }

    private func teardown() {
        stopAutoScroll()
        let stream = self.stream
        self.stream = nil
        Task { try? await stream?.stopCapture() }
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        [frameWindow, toolbar, previewPanel].forEach { $0?.orderOut(nil) }
        frameWindow = nil; toolbar = nil; previewPanel = nil
        stitcher = ScrollStitcher()
        activeStitcher = nil
        preview = nil
    }

    // MARK: Capture

    private func startStream() async throws {
        try ScreenCapturer.ensurePermission()
        guard let screen else { return }
        let content = try await ScreenCapturer.content()
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { throw AppError.message("找不到这块屏幕。") }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        let scale = screen.backingScaleFactor
        configuration.sourceRect = CGRect(x: region.minX - screen.frame.minX, y: screen.frame.maxY - region.maxY, width: region.width, height: region.height)
        configuration.width = Int(region.width * scale)
        configuration.height = Int(region.height * scale)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = false
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 4
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    /// Runs on the capture queue.
    nonisolated private func process(_ buffer: CVPixelBuffer) {
        guard let stitcher = activeStitcher else { return }
        let outcome = stitcher.add(buffer)
        var image: CGImage?
        if case .moved = outcome { image = stitcher.preview(maxWidth: 360) }
        DispatchQueue.main.async { self.handle(outcome, preview: image, stitcher: stitcher) }
    }

    private func handle(_ outcome: ScrollStitcher.Outcome, preview image: CGImage?, stitcher: ScrollStitcher) {
        guard isActive, stitcher === self.stitcher else { return }
        switch outcome {
        case .unchanged:
            stillFrames += 1
            // Auto-scroll stops by itself once the end of the page is reached.
            if autoScrolling && stillFrames > 24 { stopAutoScroll(); tip = "已经到底了" }
        case .moved(let height):
            stillFrames = 0
            pixelHeight = height
            tip = nil
            if let image { preview = NSImage(cgImage: image, size: .zero) }
        case .lost:
            tip = "滚动太快了，往回滚一点"
        case .full(let height):
            pixelHeight = height
            stopAutoScroll()
            tip = "已达到最大长度"
            Toast.shared.show("已达到最大长度，自动完成", symbol: "arrow.up.and.down", tint: .orange)
            finish()
        }
    }

    // MARK: Auto-scroll

    func toggleAutoScroll() { autoScrolling ? stopAutoScroll() : startAutoScroll() }

    private func startAutoScroll() {
        guard AXIsProcessTrusted() else {
            Toast.shared.show("自动滚动需要「辅助功能」权限", symbol: "hand.raised.fill", tint: .orange, duration: 3)
            SelectionReader.requestPermission()
            return
        }
        guard let primary = NSScreen.screens.first else { return }
        // Scroll events go to the window under the pointer, so park the pointer in the middle of the area.
        let center = CGPoint(x: region.midX, y: primary.frame.maxY - region.midY)
        CGWarpMouseCursorPosition(center)
        CGAssociateMouseAndMouseCursorPosition(1)
        autoScrolling = true
        stillFrames = 0
        tip = nil
        autoTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0) else { return }
            event.location = center
            event.post(tap: .cghidEventTap)
        }
    }

    private func stopAutoScroll() {
        autoTimer?.invalidate()
        autoTimer = nil
        autoScrolling = false
    }

    // MARK: Chrome

    private func showChrome() {
        guard let screen else { return }
        // A border just outside the area, so it never appears in the frames. It ignores the mouse,
        // so scrolling inside reaches the app below.
        let border = NSWindow(contentRect: region.insetBy(dx: -3, dy: -3), styleMask: .borderless, backing: .buffered, defer: false)
        border.isOpaque = false
        border.backgroundColor = .clear
        border.ignoresMouseEvents = true
        border.level = .statusBar
        border.hasShadow = false
        border.isReleasedWhenClosed = false
        border.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        border.contentView = NSHostingView(rootView: ScrollFrameBorder())
        border.orderFrontRegardless()
        frameWindow = border

        let visible = screen.visibleFrame
        let barSize = NSSize(width: 420, height: 48)
        var barOrigin = NSPoint(x: region.midX - barSize.width / 2, y: region.minY - barSize.height - 12)
        if barOrigin.y < visible.minY + 4 { barOrigin.y = region.maxY + 12 }
        if barOrigin.y + barSize.height > visible.maxY - 4 { barOrigin.y = region.minY + 16 }
        barOrigin.x = max(visible.minX + 8, min(barOrigin.x, visible.maxX - barSize.width - 8))
        let bar = FloatingPanel(contentRect: NSRect(origin: barOrigin, size: barSize), level: .statusBar)
        bar.allowsKey = false
        bar.ignoresMouseEvents = false   // explicit: the glass does not let the pointer through
        let host = ClearHostingView(rootView: ScrollCaptureToolbar(controller: self))
        bar.contentView = host
        bar.orderFrontRegardless()
        toolbar = bar

        // The live preview sits beside the area, on whichever side has room.
        let previewWidth: CGFloat = 180
        let height = min(region.height, visible.height - 40)
        var x = region.maxX + 14
        if x + previewWidth > visible.maxX - 8 { x = region.minX - previewWidth - 14 }
        if x < visible.minX + 8 { x = region.maxX - previewWidth - 10 }
        let panel = FloatingPanel(contentRect: NSRect(x: x, y: region.maxY - height, width: previewWidth, height: height), level: .statusBar)
        panel.allowsKey = false
        panel.ignoresMouseEvents = true
        panel.contentView = ClearHostingView(rootView: ScrollCapturePreview(controller: self))
        panel.orderFrontRegardless()
        previewPanel = panel
    }

    private func installMonitors() {
        // Sclip stays in the background so the app being scrolled keeps focus; listen for keys globally.
        let handler: (NSEvent) -> Bool = { [weak self] event in
            guard let self else { return false }
            switch event.keyCode {
            case 53: self.cancel(); return true
            case 36, 76: self.finish(); return true
            default: return false
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { event in
            MainActor.assumeIsolated { _ = handler(event) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in handler(event) ? nil : event }) { monitors.append(local) }
        // Moving the mouse by hand takes over from auto-scroll.
        if let mouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { if self?.autoScrolling == true { self?.stopAutoScroll() } }
        }) { monitors.append(mouse) }
    }
}

extension ScrollCaptureController: SCStreamOutput, SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let buffer = sampleBuffer.imageBuffer else { return }
        process(buffer)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            guard self.isActive else { return }
            Toast.shared.error("长截图中断：\(error.localizedDescription)")
            self.cancel()
        }
    }
}

// MARK: - Views

private struct ScrollFrameBorder: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 3, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 2)
            .padding(0.5)
    }
}

private struct ScrollCaptureToolbar: View {
    @ObservedObject var controller: ScrollCaptureController

    var body: some View {
        HStack(spacing: 6) {
            Button { controller.toggleAutoScroll() } label: {
                Label(controller.autoScrolling ? "停止" : "自动滚动", systemImage: controller.autoScrolling ? "stop.fill" : "arrow.down.to.line")
                    .font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize()
                    .padding(.horizontal, 10).frame(height: 30)
                    .foregroundStyle(controller.autoScrolling ? Color.white : Color.primary)
                    .background(Capsule().fill(controller.autoScrolling ? Color.accentColor : Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .help("自动向下滚动，到底后自动停止")

            VStack(alignment: .leading, spacing: 0) {
                Text("\(controller.pixelWidth) × \(controller.pixelHeight)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                if let tip = controller.tip {
                    Text(tip).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)

            Spacer(minLength: 4)
            IconButton(symbol: "xmark", help: "取消 (Esc)", size: 30) { controller.cancel() }
            Button { controller.finish() } label: {
                Label("完成", systemImage: "checkmark")
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                    .foregroundStyle(.white).padding(.horizontal, 12).frame(height: 30)
                    .background(Capsule().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
            .help("完成 (回车)")
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassSurface(cornerRadius: 24)
        .padding(1)
    }
}

private struct ScrollCapturePreview: View {
    @ObservedObject var controller: ScrollCaptureController

    var body: some View {
        VStack {
            if let preview = controller.preview {
                // Pinned to the bottom, so the newest part stays visible as the image grows.
                Image(nsImage: preview).resizable().aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            } else {
                Spacer()
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if controller.preview != nil { RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial) }
        }
    }
}
