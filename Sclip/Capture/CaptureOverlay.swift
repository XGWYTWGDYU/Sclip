import AppKit
import SwiftUI
import ScreenCaptureKit

enum CaptureTool: String { case area, window, fullscreen }
enum CaptureMode: String { case screenshot, record }

/// What the user chose in the overlay. Geometry is in AppKit global coordinates.
enum OverlayResult {
    case region(CGRect, NSScreen)
    case window(WindowInfo)
    case windowPart(WindowInfo, CGRect)
    case screen(NSScreen)
}

/// The "waiting to capture" state: a dimmed, frozen copy of every screen, with region dragging,
/// window hover-highlighting and a floating toolbar for mode, timer and recording.
@MainActor
final class CaptureOverlayController: ObservableObject {
    @Published var tool: CaptureTool = .area
    @Published var mode: CaptureMode = .screenshot
    @Published var timer = 0
    /// Recording output chosen in the hub; every new capture session starts with MP4.
    @Published var recordGIF = false
    /// Cursor, clicks and sound for this recording; starts from the settings each session.
    @Published var recordOptions = RecordingOptions(cursor: true, clicks: false, systemAudio: false, microphone: false)
    @Published private(set) var lockedRegion = false
    /// Only region picking (OCR / translation): no toolbar, no window or screen modes.
    private(set) var regionOnly = false
    /// In region-only mode, whether hovering highlights windows and a click takes the whole window.
    private var regionPicksWindows = true
    var hint: String?

    private(set) var frozen: [CGDirectDisplayID: CGImage] = [:]
    private var overlays: [OverlayWindow] = []
    private var hud: FloatingPanel?
    private var windowList: [WindowInfo] = []
    private var completion: ((OverlayResult?, CGImage?) -> Void)?
    private var keyMonitor: Any?
    private var previousApp: NSRunningApplication?

    // Interaction state, global coordinates.
    private(set) var selection: CGRect?
    private(set) var hoveredWindow: WindowInfo?
    private(set) var hoveredViewport: CGRect?
    private var browserViewports: [CGWindowID: [CGRect]] = [:]
    private var preCapturedPopovers: [CGWindowID: CGImage] = [:]
    private var viewportTask: Task<Void, Never>?
    private(set) var mouse: NSPoint = NSEvent.mouseLocation
    private var dragStart: NSPoint?
    private var dragScreen: NSScreen?
    private var dragging = false
    private var editHandle: Int?          // 0-7 handles, 8 = move
    private var editOrigin: CGRect = .zero

    var isActive: Bool { !overlays.isEmpty }

    func begin(mode: CaptureMode, tool: CaptureTool, regionOnly: Bool = false, pickWindows: Bool = true, showToolbar: Bool = true, hint: String? = nil,
               completion: @escaping (OverlayResult?, CGImage?) -> Void) async {
        guard !isActive else { return }
        do { try ScreenCapturer.ensurePermission() } catch { Toast.shared.error(error.localizedDescription); completion(nil, nil); return }
        self.mode = mode
        self.tool = tool
        recordGIF = false
        recordOptions = .fromPreferences
        self.regionOnly = regionOnly
        regionPicksWindows = pickWindows
        self.hint = hint
        self.completion = completion
        selection = nil; hoveredWindow = nil; hoveredViewport = nil; browserViewports = [:]; preCapturedPopovers = [:]; lockedRegion = false; dragging = false; dragStart = nil
        viewportTask?.cancel()
        if !regionOnly || pickWindows {
            windowList = ScreenCapturer.windows(includeSystem: true)
            let candidateWindows = windowList
            viewportTask = Task { @MainActor [weak self] in
                let discovered = await BrowserViewportFinder.discover(for: candidateWindows)
                guard let self, !Task.isCancelled else { return }
                self.browserViewports = discovered
                if self.isActive {
                    self.mouseMoved(to: self.mouse)
                }
            }
        } else {
            windowList = []
        }
        frozen = [:]
        // Screenshots and OCR always work on a frozen copy of the screen; recording stays live.
        if mode == .screenshot {
            if let content = try? await ScreenCapturer.content() {
                await withTaskGroup(of: (CGDirectDisplayID, CGImage?).self) { group in
                    for screen in NSScreen.screens {
                        let id = screen.displayID
                        group.addTask { @MainActor in (id, try? await ScreenCapturer.captureDisplay(screen, content: content)) }
                    }
                    for await (id, image) in group { if let image { frozen[id] = image } }
                }
                // Pre-capture open popovers (Battery / Control Center / Netoff) via standard ScreenCaptureKit
                // BEFORE NSApp.activate auto-dismisses them.
                let popovers = windowList.filter { $0.kind == .popover }
                let shadow = Preferences.shared.windowShadow
                for popover in popovers {
                    if let shot = try? await ScreenCapturer.captureWindow(popover.id, shadow: shadow) {
                        preCapturedPopovers[popover.id] = shot
                    }
                }
            }
        }
        for screen in NSScreen.screens {
            let window = OverlayWindow(screen: screen, controller: self)
            overlays.append(window)
            window.orderFrontRegardless()
        }
        // Activating Sclip raises its other windows too; remember who was in front to hand focus back afterwards.
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        NSApp.activate(ignoringOtherApps: true)
        (overlays.first { $0.screen === NSScreen.containing(NSEvent.mouseLocation) } ?? overlays.first)?.makeKey()
        if showToolbar && !regionOnly { showHUD() }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.isActive else { return event }
            // Option switches between a sheet and the window it belongs to.
            if event.type == .flagsChanged { self.mouseMoved(to: self.mouse); return event }
            return self.handleKey(event) ? nil : event
        }
        mouseMoved(to: NSEvent.mouseLocation)
    }

    private func showHUD() {
        let host = ClearHostingView(rootView: CaptureHUDView(controller: self))
        var size = host.fittingSize
        size.width += 8
        let screen = NSScreen.containing(NSEvent.mouseLocation) ?? NSScreen.main!
        let panel = FloatingPanel(contentRect: NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.minY + 56, width: size.width, height: size.height),
                                  level: .init(rawValue: NSWindow.Level.screenSaver.rawValue + 1))
        panel.allowsKey = false
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.contentView = host
        panel.orderFrontRegardless()
        hud = panel
        DispatchQueue.main.async { [weak self] in self?.resizeHUD() }
    }

    /// The overlay is the key window, so it gets mouse-moved events even under the toolbar.
    func isOverToolbar(_ point: NSPoint) -> Bool { hud?.frame.contains(point) ?? false }

    func resizeHUD() {
        guard let hud, let host = hud.contentView else { return }
        var size = host.fittingSize
        size.width += 8
        let frame = hud.frame
        hud.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.minY, width: size.width, height: size.height), display: true, animate: false)
    }

    // MARK: Ending

    func cancel() { finish(nil) }

    func finish(_ result: OverlayResult?) {
        guard isActive else { return }
        var image: CGImage?
        if let result {
            switch result {
            case .region(let rect, let screen):
                image = frozen[screen.displayID].flatMap { ScreenCapturer.crop($0, screen: screen, rect: rect) }
            case .screen(let screen):
                image = frozen[screen.displayID]
            case .window(let window):
                image = window.kind == .popover ? preCapturedPopovers[window.id] : nil
            case .windowPart:
                image = nil
            }
        }
        viewportTask?.cancel()
        viewportTask = nil
        browserViewports = [:]
        preCapturedPopovers = [:]
        hoveredViewport = nil
        overlays.forEach { $0.orderOut(nil) }
        overlays.removeAll()
        // Give focus back to the app that was in front, so Sclip's editors or settings don't stay raised over it.
        previousApp?.activate()
        previousApp = nil
        hud?.orderOut(nil)
        hud = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        frozen = [:]
        let callback = completion
        completion = nil
        callback?(result, image)
    }

    func captureFullScreen() {
        let screen = hud?.screen ?? NSScreen.containing(NSEvent.mouseLocation) ?? NSScreen.main!
        finish(.screen(screen))
    }

    func startLockedRecording() {
        guard let selection, let screen = dragScreen else { return }
        finish(.region(selection, screen))
    }

    // MARK: Input

    private func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: cancel(); return true                                        // Esc
        case 36, 76:                                                          // Return
            if lockedRegion { startLockedRecording() }
            else if !regionOnly && tool == .fullscreen { captureFullScreen() }
            return true
        case 49:                                                              // Space toggles area / window
            if !regionOnly && !dragging { tool = tool == .window ? .area : .window; mouseMoved(to: mouse) }
            return true
        default: return false
        }
    }

    /// Window highlighting only in window mode (and OCR picking); area mode is pure dragging.
    private var picksWindows: Bool { regionOnly ? regionPicksWindows : tool == .window }

    func mouseMoved(to point: NSPoint) {
        mouse = point
        if !dragging && !lockedRegion {
            hoveredWindow = picksWindows ? window(at: point) : nil
            hoveredViewport = hoveredWindow.flatMap { viewport(at: point, in: $0) }
        }
        redraw()
    }

    func mouseDown(at point: NSPoint) {
        mouse = point
        if lockedRegion, let selection {
            if let handle = handle(at: point, in: selection) { editHandle = handle; editOrigin = selection; dragStart = point; return }
            if selection.contains(point) { editHandle = 8; editOrigin = selection; dragStart = point; return }
            lockedRegion = false
            self.selection = nil
            DispatchQueue.main.async { self.resizeHUD() }
        }
        dragStart = point
        dragScreen = NSScreen.containing(point)
        dragging = false
    }

    func mouseDragged(to point: NSPoint) {
        mouse = point
        guard let start = dragStart else { return }
        if let handle = editHandle {
            selection = edited(editOrigin, handle: handle, delta: NSPoint(x: point.x - start.x, y: point.y - start.y))
            redraw()
            return
        }
        guard regionOnly || tool == .area else { return }
        if !dragging && hypot(point.x - start.x, point.y - start.y) > 3 { dragging = true; hoveredWindow = nil; hoveredViewport = nil }
        guard dragging else { return }
        var rect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y))
        if let screen = dragScreen { rect = rect.intersection(screen.frame) }
        selection = rect.integral
        redraw()
    }

    func mouseUp(at point: NSPoint) {
        mouse = point
        defer { dragStart = nil; editHandle = nil }
        if editHandle != nil { return }
        if dragging, let selection, selection.width >= 4, selection.height >= 4 {
            dragging = false
            if mode == .record && !regionOnly {
                lockedRegion = true
                DispatchQueue.main.async { self.resizeHUD() }
                redraw()
            } else if let screen = dragScreen {
                finish(.region(selection, screen))
            }
            return
        }
        dragging = false
        selection = nil
        // A click: window under the cursor, or the whole screen.
        if tool == .fullscreen, let screen = NSScreen.containing(point) { finish(.screen(screen)); return }
        guard picksWindows else { redraw(); return }
        if let window = window(at: point) {
            if let viewport = viewport(at: point, in: window) {
                if regionOnly, let screen = NSScreen.containing(point) { finish(.region(viewport.intersection(screen.frame), screen)) }
                else { finish(.windowPart(window, viewport)) }
                return
            }
            if regionOnly, let screen = NSScreen.containing(point) { finish(.region(window.frame.intersection(screen.frame), screen)) }
            else { finish(.window(window)) }
            return
        }
        if !regionOnly, let screen = NSScreen.containing(point) { finish(.screen(screen)) }
        redraw()
    }

    /// The window under the pointer. A sheet is picked on its own; with Option held, its whole window (sheet included).
    private func window(at point: NSPoint) -> WindowInfo? {
        guard let window = windowList.first(where: { $0.frame.contains(point) }) else { return nil }
        if NSEvent.modifierFlags.contains(.option), let parent = ScreenCapturer.sheetParent(of: window, in: windowList) { return parent }
        return window
    }

    /// Visible webpage viewport inside a browser window under `point`; moving to the top bar selects the full window.
    private func viewport(at point: NSPoint, in window: WindowInfo) -> CGRect? {
        guard let rects = browserViewports[window.id] else { return nil }
        return rects.first { $0.contains(point) }
    }

    func redraw() {
        overlays.forEach { window in
            window.contentView?.needsDisplay = true
            if let view = window.contentView { window.invalidateCursorRects(for: view) }
        }
    }

    // MARK: Region editing (recording)

    static func handlePoints(_ r: CGRect) -> [NSPoint] {
        [NSPoint(x: r.minX, y: r.minY), NSPoint(x: r.midX, y: r.minY), NSPoint(x: r.maxX, y: r.minY), NSPoint(x: r.maxX, y: r.midY),
         NSPoint(x: r.maxX, y: r.maxY), NSPoint(x: r.midX, y: r.maxY), NSPoint(x: r.minX, y: r.maxY), NSPoint(x: r.minX, y: r.midY)]
    }
    private func handle(at point: NSPoint, in rect: CGRect) -> Int? {
        Self.handlePoints(rect).firstIndex { hypot($0.x - point.x, $0.y - point.y) < 9 }
    }
    private func edited(_ r: CGRect, handle: Int, delta d: NSPoint) -> CGRect {
        var minX = r.minX, minY = r.minY, maxX = r.maxX, maxY = r.maxY
        switch handle {
        case 8: minX += d.x; maxX += d.x; minY += d.y; maxY += d.y
        default:
            if [0, 6, 7].contains(handle) { minX += d.x }
            if [2, 3, 4].contains(handle) { maxX += d.x }
            if [0, 1, 2].contains(handle) { minY += d.y }
            if [4, 5, 6].contains(handle) { maxY += d.y }
        }
        var rect = CGRect(x: min(minX, maxX), y: min(minY, maxY), width: max(8, abs(maxX - minX)), height: max(8, abs(maxY - minY)))
        if let screen = dragScreen?.frame {
            rect.origin.x = max(screen.minX, min(rect.minX, screen.maxX - rect.width))
            rect.origin.y = max(screen.minY, min(rect.minY, screen.maxY - rect.height))
            rect = rect.intersection(screen)
        }
        return rect.integral
    }
}

// MARK: - Overlay window & view

final class OverlayWindow: NSWindow {
    init(screen: NSScreen, controller: CaptureOverlayController) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Appear and disappear instantly: the frozen frame must replace the live screen without a fade.
        animationBehavior = .none
        contentView = OverlayView(screen: screen, controller: controller)
    }
    override var canBecomeKey: Bool { true }
}

final class OverlayView: NSView {
    private let targetScreen: NSScreen
    private weak var controller: CaptureOverlayController?

    init(screen: NSScreen, controller: CaptureOverlayController) {
        self.targetScreen = screen
        self.controller = controller
        super.init(frame: NSRect(origin: .zero, size: screen.frame.size))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// Crosshair when drawing a region, a camera when picking a window, the arrow for a whole screen.
    private var cursor: NSCursor {
        guard let controller, !controller.isOverToolbar(NSEvent.mouseLocation) else { return .arrow }
        if controller.regionOnly || controller.tool == .area { return .crosshair }
        return controller.tool == .window ? Self.camera : .arrow
    }

    private static let camera: NSCursor = {
        let size = NSSize(width: 30, height: 30)
        let configuration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let symbol = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { return false }
            func tinted(_ color: NSColor) -> NSImage {
                NSImage(size: symbol.size, flipped: false) { r in
                    symbol.draw(in: r); color.set(); r.fill(using: .sourceAtop); return true
                }
            }
            let origin = NSPoint(x: (rect.width - symbol.size.width) / 2, y: (rect.height - symbol.size.height) / 2)
            // A dark outline keeps the white camera readable on light backgrounds.
            let outline = tinted(.black.withAlphaComponent(0.55))
            for dx in [-1.5, 0, 1.5] { for dy in [-1.5, 0, 1.5] where dx != 0 || dy != 0 {
                outline.draw(at: NSPoint(x: origin.x + dx, y: origin.y + dy), from: .zero, operation: .sourceOver, fraction: 1)
            } }
            tinted(.white).draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()
    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
    override func cursorUpdate(with event: NSEvent) { cursor.set() }

    private func global(_ event: NSEvent) -> NSPoint {
        let local = event.locationInWindow
        return NSPoint(x: local.x + targetScreen.frame.minX, y: local.y + targetScreen.frame.minY)
    }
    private func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -targetScreen.frame.minX, dy: -targetScreen.frame.minY) }

    override func mouseMoved(with event: NSEvent) { cursor.set(); controller?.mouseMoved(to: global(event)) }
    override func mouseDown(with event: NSEvent) { controller?.mouseDown(at: global(event)) }
    override func mouseDragged(with event: NSEvent) { controller?.mouseDragged(to: global(event)) }
    override func mouseUp(with event: NSEvent) { controller?.mouseUp(at: global(event)) }
    override func rightMouseDown(with event: NSEvent) { controller?.cancel() }

    override func draw(_ dirtyRect: NSRect) {
        guard let controller, let context = NSGraphicsContext.current?.cgContext else { return }
        if let image = controller.frozen[targetScreen.displayID] {
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
        }
        // The highlighted area stays bright; everything else is dimmed.
        var highlight: CGRect?
        var label: String?
        if let selection = controller.selection, selection.intersects(targetScreen.frame) {
            highlight = local(selection)
            let scale = targetScreen.backingScaleFactor
            label = "\(Int(selection.width * scale)) × \(Int(selection.height * scale))"
        } else if controller.tool == .fullscreen && !controller.regionOnly {
            if NSMouseInRect(controller.mouse, targetScreen.frame, false) { highlight = bounds }
        } else if let window = controller.hoveredWindow, window.frame.intersects(targetScreen.frame) {
            if let viewport = controller.hoveredViewport, viewport.intersects(targetScreen.frame) {
                highlight = local(viewport)
                label = "\(window.owner) · 网页"
            } else {
                highlight = local(window.frame)
                label = window.owner + (window.title.isEmpty ? "" : " — " + window.title)
            }
        }
        let dim = NSBezierPath(rect: bounds)
        if let highlight { dim.append(NSBezierPath(rect: highlight)); dim.windingRule = .evenOdd }
        NSColor.black.withAlphaComponent(controller.frozen.isEmpty ? 0.28 : 0.38).setFill()
        dim.fill()

        if let highlight {
            let border = NSBezierPath(rect: highlight.insetBy(dx: -0.75, dy: -0.75))
            border.lineWidth = 1.5
            NSColor.white.withAlphaComponent(0.95).setStroke()
            border.stroke()
            if controller.hoveredWindow != nil && controller.selection == nil {
                NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
                NSBezierPath(rect: highlight).fill()
            }
            if controller.lockedRegion, let selection = controller.selection {
                for point in CaptureOverlayController.handlePoints(local(selection)) {
                    let dot = NSBezierPath(ovalIn: NSRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10))
                    NSColor.white.setFill(); dot.fill()
                    NSColor.controlAccentColor.setStroke(); dot.lineWidth = 1.5; dot.stroke()
                }
            }
            if let label { drawLabel(label, near: highlight) }
        }
        // Crosshair lines across the whole screen while choosing or dragging a region.
        if controller.regionOnly || controller.tool == .area, !controller.lockedRegion,
           NSMouseInRect(controller.mouse, targetScreen.frame, false), !controller.isOverToolbar(NSEvent.mouseLocation) {
            let p = NSPoint(x: (controller.mouse.x - targetScreen.frame.minX).rounded(.down) + 0.5,
                            y: (controller.mouse.y - targetScreen.frame.minY).rounded(.down) + 0.5)
            let guides = NSBezierPath()
            guides.move(to: NSPoint(x: bounds.minX, y: p.y)); guides.line(to: NSPoint(x: bounds.maxX, y: p.y))
            guides.move(to: NSPoint(x: p.x, y: bounds.minY)); guides.line(to: NSPoint(x: p.x, y: bounds.maxY))
            // A dark halo under a white line keeps it visible on any background.
            guides.lineWidth = 3
            NSColor.black.withAlphaComponent(0.25).setStroke()
            guides.stroke()
            guides.lineWidth = 1
            NSColor.white.withAlphaComponent(0.85).setStroke()
            guides.stroke()
            if controller.selection == nil {
                let scale = targetScreen.backingScaleFactor
                drawLabel("\(Int(p.x * scale)), \(Int((bounds.height - p.y) * scale))", near: NSRect(x: p.x + 14, y: p.y - 34, width: 0, height: 0), inside: false)
            }
        }
        if let hint = controller.hint, NSMouseInRect(controller.mouse, targetScreen.frame, false) {
            drawLabel(hint, near: NSRect(x: bounds.midX, y: bounds.maxY - 80, width: 0, height: 0), centered: true, large: true)
        }
    }

    private func drawLabel(_ text: String, near rect: CGRect, inside: Bool = false, centered: Bool = false, large: Bool = false) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: large ? 14 : 11, weight: .semibold), .foregroundColor: NSColor.white]
        let string = NSAttributedString(string: text, attributes: attributes)
        let size = string.size()
        let padding: CGFloat = large ? 10 : 6
        var origin = centered ? NSPoint(x: rect.minX - size.width / 2 - padding, y: rect.minY) : NSPoint(x: rect.minX, y: rect.maxY + 6)
        if !centered && origin.y + size.height + padding > bounds.maxY { origin.y = rect.maxY - size.height - padding * 1.5 - 6 }
        origin.x = max(4, min(origin.x, bounds.maxX - size.width - padding * 2 - 4))
        let box = NSRect(x: origin.x, y: origin.y, width: size.width + padding * 2, height: size.height + padding)
        NSColor.black.withAlphaComponent(0.66).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
        string.draw(at: NSPoint(x: box.minX + padding, y: box.minY + padding / 2))
    }
}

// MARK: - Toolbar

struct CaptureHUDView: View {
    @ObservedObject var controller: CaptureOverlayController

    var body: some View {
        HStack(spacing: 4) {
            tool(.area, "rectangle.dashed", "区域")
            tool(.window, "macwindow", "窗口")
            Button { controller.tool = .fullscreen; controller.captureFullScreen() } label: { label("display", "全屏", active: false) }
                .buttonStyle(.plain).help("截取整块屏幕")
            if controller.mode == .screenshot {
                Button {
                    controller.cancel()
                    DispatchQueue.main.async { ScrollCaptureController.shared.start() }
                } label: { label("arrow.up.and.down.text.horizontal", "长截图", active: false) }
                    .buttonStyle(.plain).help("滚动截取比屏幕更长的内容")
            }
            divider
            Button { controller.timer = [0, 3, 5, 10][([0, 3, 5, 10].firstIndex(of: controller.timer)! + 1) % 4] } label: {
                label("timer", controller.timer == 0 ? "定时" : "\(controller.timer) 秒", active: controller.timer > 0)
            }.buttonStyle(.plain).help("点击切换延时：关 / 3 / 5 / 10 秒")
            divider
            HStack(spacing: 0) {
                modeButton(.screenshot, "camera.fill", "截图")
                modeButton(.record, "record.circle", "录屏")
            }
            .padding(2)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
            if controller.mode == .record {
                // Output format for this recording.
                HStack(spacing: 0) {
                    formatButton("MP4", gif: false)
                    formatButton("GIF", gif: true)
                }
                .padding(2)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .help("录制为 MP4 视频，或 GIF 动图（无声音）")
                Menu {
                    Toggle("显示鼠标指针", isOn: $controller.recordOptions.cursor)
                    Toggle("高亮鼠标点击", isOn: $controller.recordOptions.clicks)
                    Divider()
                    Toggle("录制系统声音", isOn: $controller.recordOptions.systemAudio)
                    Toggle("录制麦克风", isOn: $controller.recordOptions.microphone)
                } label: {
                    label("slider.horizontal.3", "选项", active: false)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("本次录制的鼠标与声音选项（默认来自设置）")
            }
            if controller.lockedRegion {
                Button { controller.startLockedRecording() } label: {
                    Label("开始录制", systemImage: "record.circle.fill").font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                        .foregroundStyle(.white).padding(.horizontal, 12).frame(height: 30)
                        .background(Capsule().fill(Color.accentColor))
                }.buttonStyle(.plain).transition(.scale.combined(with: .opacity))
            }
            divider
            IconButton(symbol: "xmark", help: "取消 (Esc)", size: 30) { controller.cancel() }
        }
        .padding(7)
        // The crosshair hides while the pointer is over the toolbar and comes back when it leaves.
        .onHover { _ in controller.redraw() }
        .fixedSize()
        .glassSurface(cornerRadius: 22)
        .padding(10)
        .animation(Design.springy, value: controller.lockedRegion)
        .animation(Design.springy, value: controller.mode)
    }

    private var divider: some View { Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 22).padding(.horizontal, 3) }

    private func tool(_ tool: CaptureTool, _ symbol: String, _ title: String) -> some View {
        Button { controller.tool = tool; controller.mouseMoved(to: controller.mouse) } label: { label(symbol, title, active: controller.tool == tool) }
            .buttonStyle(.plain)
    }
    private func label(_ symbol: String, _ title: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
            Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, 10).frame(height: 30)
        .foregroundStyle(active ? Color.white : Color.primary.opacity(0.8))
        .background { if active { Capsule().fill(Color.accentColor) } }
        .contentShape(Capsule())
    }
    private func formatButton(_ title: String, gif: Bool) -> some View {
        Button { controller.recordGIF = gif } label: {
            Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(1).fixedSize()
                .foregroundStyle(controller.recordGIF == gif ? Color.primary : Color.secondary)
                .padding(.horizontal, 9).frame(height: 26)
                .background { if controller.recordGIF == gif { Capsule().fill(Color(nsColor: .controlBackgroundColor).opacity(0.9)).shadow(color: .black.opacity(0.12), radius: 2, y: 1) } }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func modeButton(_ mode: CaptureMode, _ symbol: String, _ title: String) -> some View {
        Button {
            controller.mode = mode
            DispatchQueue.main.async { controller.resizeHUD() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(mode == .record && controller.mode == .record ? Color.red : Color.primary.opacity(0.8))
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).fixedSize()
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background { if controller.mode == mode { Capsule().fill(Color(nsColor: .controlBackgroundColor).opacity(0.9)).shadow(color: .black.opacity(0.12), radius: 2, y: 1) } }
            .contentShape(Capsule())
        }.buttonStyle(.plain)
    }
}

// MARK: - Countdown

@MainActor
enum Countdown {
    /// Shows a large countdown in the middle of the screen; returns false if cancelled with Esc.
    static func run(seconds: Int, on screen: NSScreen?) async -> Bool {
        guard seconds > 0 else { return true }
        let model = CountdownModel(value: seconds)
        let host = ClearHostingView(rootView: CountdownView(model: model))
        let size = NSSize(width: 180, height: 180)
        let frame = (screen ?? NSScreen.main!).frame
        let panel = FloatingPanel(contentRect: NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height), level: .screenSaver)
        panel.allowsKey = false
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.contentView = host
        panel.orderFrontRegardless()
        var cancelled = false
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { if $0.keyCode == 53 { cancelled = true } }
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { if $0.keyCode == 53 { cancelled = true; return nil }; return $0 }
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let local { NSEvent.removeMonitor(local) }
            panel.orderOut(nil)
        }
        for value in stride(from: seconds, through: 1, by: -1) {
            model.value = value
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if cancelled { return false }
            }
        }
        panel.orderOut(nil)
        try? await Task.sleep(nanoseconds: 60_000_000)
        return true
    }
}

@MainActor
final class CountdownModel: ObservableObject {
    @Published var value: Int
    init(value: Int) { self.value = value }
}

private struct CountdownView: View {
    @ObservedObject var model: CountdownModel
    var body: some View {
        Text("\(model.value)")
            .font(.system(size: 72, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText(countsDown: true))
            .frame(width: 140, height: 140)
            .glassSurface(cornerRadius: 70)
            .animation(Design.springy, value: model.value)
            .padding(20)
    }
}
