import AppKit
import SwiftUI

/// Circle to Search: freezes the screen, lets the user circle something and searches it.
/// - Ultra-light scrim (8% black + 4% radial vignette) and gentle 4-point ambient shimmer (no heavy glow or dark dim).
/// - The freehand line is white with a soft accent-colored halo.
/// - Holding Shift or releasing a circle shows glass corner brackets with a slowly turning ring of color behind them.
@MainActor
final class CircleSearchController: ObservableObject {
    static let shared = CircleSearchController()

    private var frozen: [CGDirectDisplayID: CGImage] = [:]
    private var windows: [CircleSearchWindow] = []
    private var keyMonitor: Any?
    private var previousApp: NSRunningApplication?
    private var busy = false

    @Published private(set) var activeDisplayID: CGDirectDisplayID?
    @Published private(set) var lassoPoints: [CGPoint] = []       // SwiftUI top-left coords on active screen
    @Published private(set) var cursorPoint: CGPoint?             // SwiftUI top-left coords on active screen
    @Published private(set) var rippleOrigin: CGPoint = .zero     // SwiftUI top-left coords where trigger ripple starts
    @Published private(set) var rippleStartDate: Date?
    @Published private(set) var isDragging = false
    @Published private(set) var rectangleMode = false
    @Published private(set) var rectPreview: CGRect?              // only shown in Shift-rectangle mode
    @Published private(set) var snappedBrackets: CGRect?          // shown briefly on release
    @Published private(set) var appeared = false

    private var activeScreen: NSScreen?
    private var dragStartGlobal: NSPoint?
    private var lassoGlobal: [NSPoint] = []
    private var activeGlobalRect: CGRect?

    var isActive: Bool { !windows.isEmpty }

    func start() {
        guard !isActive, !busy else { return }
        if CaptureCoordinator.shared.overlay.isActive { return }
        busy = true
        Task { @MainActor in
            defer { self.busy = false }
            do {
                try ScreenCapturer.ensurePermission()
            } catch {
                Toast.shared.error(error.localizedDescription)
                return
            }
            var captured: [CGDirectDisplayID: CGImage] = [:]
            if let content = try? await ScreenCapturer.content() {
                await withTaskGroup(of: (CGDirectDisplayID, CGImage?).self) { group in
                    for screen in NSScreen.screens {
                        let id = screen.displayID
                        group.addTask { @MainActor in
                            (id, try? await ScreenCapturer.captureDisplay(screen, content: content))
                        }
                    }
                    for await (id, image) in group {
                        if let image { captured[id] = image }
                    }
                }
            }
            guard !captured.isEmpty else {
                Toast.shared.error("无法截取屏幕内容。")
                return
            }
            self.frozen = captured
            self.resetStroke()
            self.appeared = false

            let mouseGlobal = NSEvent.mouseLocation
            let pointerScreen = NSScreen.containing(mouseGlobal) ?? NSScreen.main
            if let pointerScreen {
                let origin = self.toSwiftUIPoint(mouseGlobal, on: pointerScreen)
                self.activeDisplayID = pointerScreen.displayID
                self.cursorPoint = origin
                self.rippleOrigin = origin
            }
            self.rippleStartDate = Date()

            for screen in NSScreen.screens {
                let window = CircleSearchWindow(
                    screen: screen,
                    controller: self,
                    image: captured[screen.displayID],
                    showHint: screen === pointerScreen
                )
                self.windows.append(window)
                window.orderFrontRegardless()
            }

            let front = NSWorkspace.shared.frontmostApplication
            self.previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            NSApp.activate(ignoringOtherApps: true)
            (self.windows.first { $0.targetScreen === pointerScreen } ?? self.windows.first)?.makeKey()

            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.25)) {
                    self.appeared = true
                }
            }

            self.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                guard let self, self.isActive else { return event }
                if event.keyCode == 53 { self.cancel(); return nil } // Esc
                return event
            }
        }
    }

    func cancel() {
        dismiss(restorePreviousApp: true)
    }

    private func resetStroke() {
        activeScreen = nil
        dragStartGlobal = nil
        lassoGlobal = []
        lassoPoints = []
        isDragging = false
        rectangleMode = false
        rectPreview = nil
        snappedBrackets = nil
        activeGlobalRect = nil
    }

    private func dismiss(restorePreviousApp: Bool) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        frozen.removeAll()
        appeared = false
        cursorPoint = nil
        rippleStartDate = nil
        activeDisplayID = nil
        resetStroke()
        NSCursor.arrow.set()
        if restorePreviousApp {
            previousApp?.activate(options: [])
        }
        previousApp = nil
    }

    // MARK: Pointer handling (global AppKit coordinates, bottom-left origin)

    func mouseMoved(to point: NSPoint) {
        guard !isDragging, snappedBrackets == nil, let screen = NSScreen.containing(point) else { return }
        activeDisplayID = screen.displayID
        cursorPoint = toSwiftUIPoint(point, on: screen)
    }

    func mouseDown(at point: NSPoint, shift: Bool) {
        guard snappedBrackets == nil, let screen = NSScreen.containing(point) else { return }
        activeScreen = screen
        activeDisplayID = screen.displayID
        dragStartGlobal = point
        isDragging = true
        rectangleMode = shift
        let local = toSwiftUIPoint(point, on: screen)
        cursorPoint = local
        lassoGlobal = [point]
        lassoPoints = [local]
        rectPreview = nil
        activeGlobalRect = nil
    }

    func mouseDragged(to point: NSPoint, shift: Bool) {
        guard snappedBrackets == nil, let start = dragStartGlobal, let screen = activeScreen else { return }
        let clamped = NSPoint(
            x: max(screen.frame.minX, min(screen.frame.maxX, point.x)),
            y: max(screen.frame.minY, min(screen.frame.maxY, point.y))
        )
        let local = toSwiftUIPoint(clamped, on: screen)
        cursorPoint = local
        if shift { rectangleMode = true }
        if rectangleMode {
            let globalRect = CGRect(
                x: min(start.x, clamped.x),
                y: min(start.y, clamped.y),
                width: abs(clamped.x - start.x),
                height: abs(clamped.y - start.y)
            ).integral
            activeGlobalRect = globalRect
            rectPreview = toSwiftUIRect(globalRect, on: screen)
        } else {
            if let last = lassoGlobal.last, hypot(clamped.x - last.x, clamped.y - last.y) >= 2.0 {
                lassoGlobal.append(clamped)
                lassoPoints.append(local)
            }
            activeGlobalRect = boundingRect(of: lassoGlobal, in: screen.frame)
        }
    }

    func mouseUp(at point: NSPoint) {
        guard snappedBrackets == nil else { return }
        isDragging = false
        guard let screen = activeScreen, let rect = activeGlobalRect, rect.width >= 14, rect.height >= 14 else {
            resetStroke()
            return
        }
        guard let displayImage = frozen[screen.displayID],
              let cropped = ScreenCapturer.crop(displayImage, screen: screen, rect: rect) else {
            dismiss(restorePreviousApp: true)
            Toast.shared.error("无法裁剪所选区域。")
            return
        }

        let localRect = toSwiftUIRect(rect, on: screen)
        withAnimation(.easeOut(duration: 0.16)) {
            lassoPoints = []
            rectPreview = nil
            snappedBrackets = localRect
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, self.isActive else { return }
            self.dismiss(restorePreviousApp: false)
            LensResultPanelController.shared.show(image: cropped, near: rect, on: screen)
        }
    }

    private func toSwiftUIPoint(_ global: NSPoint, on screen: NSScreen) -> CGPoint {
        CGPoint(
            x: global.x - screen.frame.minX,
            y: screen.frame.maxY - global.y
        )
    }

    private func toSwiftUIRect(_ global: CGRect, on screen: NSScreen) -> CGRect {
        CGRect(
            x: global.minX - screen.frame.minX,
            y: screen.frame.maxY - global.maxY,
            width: global.width,
            height: global.height
        )
    }

    private func boundingRect(of points: [NSPoint], in bounds: CGRect) -> CGRect? {
        guard points.count >= 2 else { return nil }
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        for p in points {
            minX = min(minX, p.x); minY = min(minY, p.y)
            maxX = max(maxX, p.x); maxY = max(maxY, p.y)
        }
        let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            .insetBy(dx: -4, dy: -4)
            .intersection(bounds)
            .integral
        return rect.isNull ? nil : rect
    }
}

// MARK: - Overlay Window & Pointer Host

private final class CircleSearchWindow: NSPanel {
    let targetScreen: NSScreen

    init(screen: NSScreen, controller: CircleSearchController, image: CGImage?, showHint: Bool) {
        targetScreen = screen
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = true
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let rootView = CircleSearchOverlayView(
            controller: controller,
            displayID: screen.displayID,
            image: image,
            showHint: showHint
        )
        let host = CircleSearchHostingView(rootView: rootView, controller: controller)
        host.frame = NSRect(origin: .zero, size: screen.frame.size)
        contentView = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { CircleSearchController.shared.cancel() }
}

private final class CircleSearchHostingView<Content: View>: NSHostingView<Content> {
    weak var controller: CircleSearchController?

    init(rootView: Content, controller: CircleSearchController) {
        self.controller = controller
        super.init(rootView: rootView)
    }
    required init(rootView: Content) { fatalError() }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    /// Always returns true global AppKit screen coordinates (bottom-left origin), immune to NSHostingView's flipped geometry.
    private func globalPoint(from event: NSEvent) -> NSPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    override func mouseMoved(with event: NSEvent) {
        controller?.mouseMoved(to: globalPoint(from: event))
    }

    override func mouseDown(with event: NSEvent) {
        controller?.mouseDown(at: globalPoint(from: event), shift: event.modifierFlags.contains(.shift))
    }

    override func mouseDragged(with event: NSEvent) {
        controller?.mouseDragged(to: globalPoint(from: event), shift: event.modifierFlags.contains(.shift))
    }

    override func mouseUp(with event: NSEvent) {
        controller?.mouseUp(at: globalPoint(from: event))
    }

    override func rightMouseDown(with event: NSEvent) {
        controller?.cancel()
    }
}

// MARK: - Visuals

private enum LensColors {
    static let spectrum: [Color] = [
        Color(red: 0.26, green: 0.52, blue: 0.96),
        Color(red: 0.92, green: 0.26, blue: 0.21),
        Color(red: 0.98, green: 0.74, blue: 0.02),
        Color(red: 0.20, green: 0.66, blue: 0.33),
        Color(red: 0.26, green: 0.52, blue: 0.96)
    ]
}

private struct CircleSearchOverlayView: View {
    @ObservedObject var controller: CircleSearchController
    let displayID: CGDirectDisplayID
    let image: CGImage?
    let showHint: Bool

    private var isActiveDisplay: Bool { controller.activeDisplayID == displayID }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                // 1. Frozen screenshot; a ripple runs over it once when the mode starts.
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                    let elapsed = controller.rippleStartDate.map { timeline.date.timeIntervalSince($0) } ?? 1.1
                    let progress = Float(max(0.0, min(1.0, elapsed / 1.1)))
                    let amplitude = Float(min(size.width, size.height) * 0.02)
                    let origin = isActiveDisplay ? controller.rippleOrigin : CGPoint(x: size.width / 2, y: size.height / 2)

                    Group {
                        if let image {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .frame(width: size.width, height: size.height)
                        } else {
                            Color.black
                        }
                    }
                    .layerEffect(
                        ShaderLibrary.lensRipple(
                            .float2(origin),
                            .float(progress),
                            .float(amplitude),
                            .float(14.0),
                            .float(9.0)
                        ),
                        maxSampleOffset: CGSize(width: CGFloat(amplitude), height: CGFloat(amplitude)),
                        isEnabled: progress < 1.0
                    )
                }

                // 2. A light scrim with a slight vignette
                ZStack {
                    Color.black.opacity(0.08)
                    RadialGradient(
                        colors: [.clear, .black.opacity(0.04)],
                        center: .center,
                        startRadius: min(size.width, size.height) * 0.35,
                        endRadius: max(size.width, size.height) * 0.70
                    )
                }
                .opacity(controller.appeared ? 1 : 0)
                .allowsHitTesting(false)

                // 3. Drifting colored light
                FourPointShimmerView(
                    size: size,
                    tip: isActiveDisplay ? controller.cursorPoint : nil,
                    dragging: isActiveDisplay && controller.isDragging && !controller.rectangleMode,
                    settled: isActiveDisplay && controller.snappedBrackets != nil
                )
                .opacity(controller.appeared ? 1 : 0)
                .allowsHitTesting(false)

                // 4. The freehand line
                if isActiveDisplay, !controller.rectangleMode, !controller.lassoPoints.isEmpty {
                    LassoStroke(points: controller.lassoPoints)
                        .frame(width: size.width, height: size.height)
                        .allowsHitTesting(false)
                }

                // 5. Brackets around the selection, on release or in Shift-rectangle mode
                if isActiveDisplay, let rect = controller.snappedBrackets ?? controller.rectPreview,
                   rect.width >= 6, rect.height >= 6 {
                    SelectionBrackets(rect: rect)
                        .allowsHitTesting(false)
                }

                // 6. Subtle top hint pill before drawing
                if showHint, controller.lassoPoints.isEmpty, controller.rectPreview == nil, controller.snappedBrackets == nil {
                    VStack {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkle.magnifyingglass")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text("画圈搜索 · 按住 ⇧ 框选 · Esc 取消")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .glassSurface(cornerRadius: 999)
                        .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
                        .padding(.top, 44)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
        }
        .ignoresSafeArea()
    }
}

/// Colored light in the corners that gathers around the cursor while drawing and fades once a selection is made.
private struct FourPointShimmerView: View {
    let size: CGSize
    let tip: CGPoint?
    let dragging: Bool
    let settled: Bool

    @State private var startDate = Date()
    @State private var fromTracking: Double = 0
    @State private var toTracking: Double = 0
    @State private var transitionStart: Date = .distantPast

    private func currentTracking(at date: Date) -> Double {
        let duration = toTracking > fromTracking ? 0.16 : 0.25
        let raw = max(0.0, min(1.0, date.timeIntervalSince(transitionStart) / duration))
        let eased = 1.0 - pow(1.0 - raw, 2.0)
        return fromTracking + (toTracking - fromTracking) * eased
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            let now = timeline.date
            let elapsed = Float(now.timeIntervalSince(startDate))
            let tracking = currentTracking(at: now)
            let targetTip = tip ?? CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            // Idle: opacity 0.40, saturation 1.0; dragging: opacity 0.50, saturation 1.0; settled: opacity 0.25, saturation 0.35
            let baseOpacity = settled ? 0.25 : 0.40
            let opacity = Float(baseOpacity + (0.50 - baseOpacity) * tracking)
            let baseSat = settled ? 0.35 : 1.0
            let saturation = Float(baseSat + (1.0 - baseSat) * tracking)

            Rectangle()
                .fill(Color.white)
                .colorEffect(
                    ShaderLibrary.lensShimmer(
                        .float2(size),
                        .float(elapsed),
                        .float(Float(tracking)),
                        .float2(targetTip),
                        .float(saturation),
                        .float(opacity)
                    )
                )
                .blendMode(.plusLighter)
        }
        .onChange(of: dragging) { _, active in
            let now = Date()
            fromTracking = currentTracking(at: now)
            toTracking = active ? 1.0 : 0.0
            transitionStart = now
        }
    }
}

/// The freehand line, smoothed through the midpoints of the recorded points.
private struct LassoStroke: View {
    let points: [CGPoint]

    var body: some View {
        Canvas { context, _ in
            guard let first = points.first else { return }
            if points.count == 1 {
                let dot = Path(ellipseIn: CGRect(x: first.x - 3, y: first.y - 3, width: 6, height: 6))
                context.fill(dot, with: .color(.white))
                return
            }
            var path = Path()
            path.move(to: first)
            if points.count == 2 {
                path.addLine(to: points[1])
            } else {
                for i in 1..<points.count {
                    let prev = points[i - 1]
                    let curr = points[i]
                    let mid = CGPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
                    path.addQuadCurve(to: mid, control: prev)
                }
                if let last = points.last { path.addLine(to: last) }
            }
            context.stroke(path, with: .color(Color.accentColor.opacity(0.16)),
                           style: StrokeStyle(lineWidth: 16, lineCap: .round, lineJoin: .round))
            context.stroke(path, with: .color(Color.white.opacity(0.22)),
                           style: StrokeStyle(lineWidth: 10, lineCap: .round, lineJoin: .round))
            context.stroke(path, with: .color(.white),
                           style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
        }
    }
}

/// A blurred ring of color behind glass corner brackets.
private struct SelectionBrackets: View {
    let rect: CGRect

    var body: some View {
        let radius = min(16, rect.width / 4, rect.height / 4)
        ZStack {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                let angle = Angle.degrees((timeline.date.timeIntervalSinceReferenceDate * 72).truncatingRemainder(dividingBy: 360))
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        AngularGradient(colors: LensColors.spectrum, center: .center, angle: angle),
                        lineWidth: 10
                    )
                    .blur(radius: 14)
                    .opacity(0.42)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }

            let brackets = StrokedBracketsShape(cornerRadius: radius, thickness: 7)
            brackets
                .fill(.ultraThinMaterial)
                .overlay(brackets.stroke(Color.white.opacity(0.45), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
        }
    }
}

/// Filled shape representing the 4 rounded L-shaped corner brackets at `thickness` width.
private struct StrokedBracketsShape: Shape {
    var cornerRadius: CGFloat
    var thickness: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = min(cornerRadius, rect.width / 4, rect.height / 4)
        let arm = min(22, max(10, min(rect.width, rect.height) * 0.22))
        var strokes = Path()

        // Top-left
        strokes.move(to: CGPoint(x: rect.minX, y: rect.minY + r + arm))
        strokes.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        strokes.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        strokes.addLine(to: CGPoint(x: rect.minX + r + arm, y: rect.minY))

        // Top-right
        strokes.move(to: CGPoint(x: rect.maxX - r - arm, y: rect.minY))
        strokes.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        strokes.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        strokes.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + r + arm))

        // Bottom-right
        strokes.move(to: CGPoint(x: rect.maxX, y: rect.maxY - r - arm))
        strokes.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        strokes.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        strokes.addLine(to: CGPoint(x: rect.maxX - r - arm, y: rect.maxY))

        // Bottom-left
        strokes.move(to: CGPoint(x: rect.minX + r + arm, y: rect.maxY))
        strokes.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        strokes.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        strokes.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r - arm))

        return strokes.strokedPath(StrokeStyle(lineWidth: thickness, lineCap: .round, lineJoin: .round))
    }
}
