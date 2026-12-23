import AppKit

/// A screenshot pinned above all windows: drag to move, scroll or pinch to zoom, double-click or Esc to close, which returns it to the floating cards.
@MainActor
final class PinnedImageWindow: NSPanel {
    private static var pinned: [PinnedImageWindow] = []
    let item: CaptureItem
    private let imageView = PinnedImageView()
    private var zoom: CGFloat = 1
    private let baseSize: NSSize

    static func isPinned(_ item: CaptureItem) -> Bool { pinned.contains { $0.item === item } }

    static func pin(_ item: CaptureItem) {
        let window = PinnedImageWindow(item: item)
        pinned.append(window)
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; window.animator().alphaValue = 1 }
    }

    init(item: CaptureItem) {
        self.item = item
        let screen = NSScreen.containing(NSEvent.mouseLocation) ?? NSScreen.main!
        var size = item.pointSize
        let limit = NSSize(width: screen.visibleFrame.width * 0.7, height: screen.visibleFrame.height * 0.7)
        let fit = min(1, limit.width / size.width, limit.height / size.height)
        size = NSSize(width: size.width * fit, height: size.height * fit)
        baseSize = size
        let origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.midY - size.height / 2)
        super.init(contentRect: NSRect(origin: origin, size: size), styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        // Above full-screen media viewers (e.g. Telegram's photo viewer), matching TranslationPanel.
        level = TranslationPanel.panelLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentAspectRatio = size
        imageView.image = item.preview
        imageView.owner = self
        contentView = imageView
    }

    override var canBecomeKey: Bool { true }

    func closePin() {
        Self.pinned.removeAll { $0 === self }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; self.animator().alphaValue = 0 }, completionHandler: {
            MainActor.assumeIsolated {
                self.orderOut(nil)
                // Unpinning hands the capture back to the floating cards instead of throwing it away.
                ThumbnailStack.shared.add(self.item)
            }
        })
    }

    func setZoom(_ value: CGFloat, around point: NSPoint? = nil) {
        zoom = max(0.2, min(4, value))
        let size = NSSize(width: baseSize.width * zoom, height: baseSize.height * zoom)
        let anchor = point ?? NSPoint(x: frame.midX, y: frame.midY)
        let rx = (anchor.x - frame.minX) / frame.width, ry = (anchor.y - frame.minY) / frame.height
        setFrame(NSRect(x: anchor.x - size.width * rx, y: anchor.y - size.height * ry, width: size.width, height: size.height), display: true)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 200 : event.scrollingDeltaY / 20
        setZoom(zoom * (1 + delta), around: NSEvent.mouseLocation)
    }
    override func magnify(with event: NSEvent) { setZoom(zoom * (1 + event.magnification), around: NSEvent.mouseLocation) }
    override func cancelOperation(_ sender: Any?) { closePin() }

    @objc func copyImage() { item.copy(); Toast.shared.show("已复制") }
    @objc func saveImage() {
        do { let url = try item.save(); Toast.shared.show("已保存到「\(url.deletingLastPathComponent().lastPathComponent)」") }
        catch { Toast.shared.error(error.localizedDescription) }
    }
    @objc func resetZoom() { setZoom(1) }
    @objc func actualSize() {
        zoom = item.pointSize.width / baseSize.width
        setZoom(zoom)
    }
    @objc func toggleOpacity() { alphaValue = alphaValue < 1 ? 1 : 0.55 }
    @objc func closeFromMenu() { closePin() }
}

private final class PinnedImageView: NSView {
    weak var owner: PinnedImageWindow?
    var image: NSImage? { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseUp(with event: NSEvent) {
        if event.clickCount == 2 { owner?.closePin(); return }
        if hovering, closeRect.contains(convert(event.locationInWindow, from: nil)) { owner?.closePin() }
    }

    private var closeRect: NSRect { NSRect(x: 8, y: bounds.maxY - 30, width: 22, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        image?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
        guard hovering else { return }
        NSColor.white.withAlphaComponent(0.5).setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        border.lineWidth = 1
        border.stroke()
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(ovalIn: closeRect).fill()
        let x = NSBezierPath()
        let c = NSPoint(x: closeRect.midX, y: closeRect.midY)
        x.move(to: NSPoint(x: c.x - 4, y: c.y - 4)); x.line(to: NSPoint(x: c.x + 4, y: c.y + 4))
        x.move(to: NSPoint(x: c.x - 4, y: c.y + 4)); x.line(to: NSPoint(x: c.x + 4, y: c.y - 4))
        x.lineWidth = 1.6
        x.lineCapStyle = .round
        NSColor.white.setStroke()
        x.stroke()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for (title, selector) in [("复制", #selector(PinnedImageWindow.copyImage)), ("保存", #selector(PinnedImageWindow.saveImage)),
                                  ("实际大小", #selector(PinnedImageWindow.actualSize)), ("适合大小", #selector(PinnedImageWindow.resetZoom)),
                                  ("切换半透明", #selector(PinnedImageWindow.toggleOpacity)), ("关闭", #selector(PinnedImageWindow.closeFromMenu))] {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = owner
            menu.addItem(item)
        }
        return menu
    }
}
