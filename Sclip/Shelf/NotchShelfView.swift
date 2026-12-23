import AppKit

// Everything the notch shelf draws. The black shape is a single CAShapeLayer driven by springs; the window around it
// never resizes, and nothing here is a drag destination (see NotchDropCatcher).

// MARK: - Geometry

/// Where the notch is and how large each state of the shelf gets.
struct NotchMetrics: Equatable {
    static let trayHeight: CGFloat = 108
    static let margin: CGFloat = 44

    /// Size of the physical notch, or of a narrow stand-in on displays without one.
    let notch: NSSize
    let hasNotch: Bool
    /// Top center of the notch in screen coordinates.
    let anchor: NSPoint

    @MainActor
    init(screen: NSScreen) {
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea, screen.safeAreaInsets.top > 0 {
            let width = screen.frame.width - left.width - right.width
            self.init(notch: NSSize(width: width, height: screen.safeAreaInsets.top), hasNotch: true,
                      anchor: NSPoint(x: screen.frame.minX + left.width + width / 2, y: screen.frame.maxY))
        } else {
            self.init(notch: NSSize(width: 8, height: 24), hasNotch: false,
                      anchor: NSPoint(x: screen.frame.midX, y: screen.frame.maxY))
        }
    }

    init(notch: NSSize, hasNotch: Bool, anchor: NSPoint) {
        self.notch = notch
        self.hasNotch = hasNotch
        self.anchor = anchor
    }

    var openSize: NSSize { NSSize(width: max(420, notch.width + 240), height: notch.height + Self.trayHeight) }
    var windowSize: NSSize { NSSize(width: openSize.width + Self.margin * 2, height: openSize.height + Self.margin) }

    static func wingWidth(count: Int) -> CGFloat { count == 0 ? 0 : (count == 1 ? 36 : 54) }

    var openRect: NSRect {
        NSRect(x: anchor.x - openSize.width / 2, y: anchor.y - openSize.height, width: openSize.width, height: openSize.height)
    }
    func pillRect(count: Int) -> NSRect {
        let wing = Self.wingWidth(count: count)
        return NSRect(x: anchor.x - notch.width / 2 - wing, y: anchor.y - notch.height, width: notch.width + wing, height: notch.height)
    }
    var windowRect: NSRect {
        NSRect(x: anchor.x - windowSize.width / 2, y: anchor.y - windowSize.height, width: windowSize.width, height: windowSize.height)
    }
}

enum NotchMode: Equatable {
    /// Just the notch, plus the marker on its left while the shelf holds files.
    case idle
    /// A drag is close: the notch bulges toward the cursor. `strength` runs 0...1, `lean` -1...1.
    case near(strength: CGFloat, lean: CGFloat)
    /// A drag is over the shelf. `pull` is the cursor offset from the shelf's center, each axis -1...1.
    case drop(pull: CGPoint)
    case open

    var isExpanded: Bool {
        switch self {
        case .idle, .near: return false
        case .drop, .open: return true
        }
    }
    var isDrop: Bool { if case .drop = self { return true } else { return false } }
}

private struct Spring {
    var value: CGFloat = 0
    var target: CGFloat = 0
    var velocity: CGFloat = 0

    mutating func step(_ dt: CGFloat, stiffness: CGFloat, damping: CGFloat) {
        velocity += ((target - value) * stiffness - velocity * damping) * dt
        value += velocity * dt
    }
    mutating func settle() { value = target; velocity = 0 }
    var isSettled: Bool { abs(target - value) < 0.1 && abs(velocity) < 1 }
}

// MARK: - Root view

@MainActor
final class NotchShelfView: ShelfLayerView {
    let tray: NotchTrayView
    private let wing = NotchWingView()
    private let shape = CAShapeLayer()
    private var metrics: NotchMetrics
    private var mode: NotchMode = .idle
    private var count = 0

    private var left = Spring(), right = Spring(), height = Spring(), ear = Spring(), rightEar = Spring(), corner = Spring()
    private var link: CADisplayLink?

    init(metrics: NotchMetrics) {
        self.metrics = metrics
        tray = NotchTrayView(metrics: metrics)
        super.init(frame: NSRect(origin: .zero, size: metrics.windowSize))
        shape.fillColor = NSColor.black.cgColor
        shape.shadowColor = NSColor.black.cgColor
        shape.shadowRadius = 14
        shape.shadowOffset = CGSize(width: 0, height: 5)
        shape.shadowOpacity = 0
        layer?.addSublayer(shape)
        tray.alphaValue = 0
        wing.alphaValue = 0
        addSubview(wing)
        addSubview(tray)
        placeSubviews()
        retarget()
        finishAnimation()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setMetrics(_ value: NotchMetrics) {
        guard value != metrics else { return }
        metrics = value
        tray.setMetrics(value)
        placeSubviews()
        retarget()
        finishAnimation()
    }

    func setMode(_ value: NotchMode) {
        guard value != mode else { return }
        let old = mode
        mode = value
        if case .drop(let pull) = value { tray.pullSlot(toward: pull) }
        if old.isExpanded != value.isExpanded {
            fade(tray, to: value.isExpanded ? 1 : 0, duration: value.isExpanded ? 0.2 : 0.1)
            updateWing()
        }
        retarget()
        startAnimation()
    }

    func setCount(_ value: Int, marker: (image: NSImage?, isPhoto: Bool)) {
        count = value
        wing.update(count: value, image: marker.image, isPhoto: marker.isPhoto)
        placeSubviews()
        updateWing()
        retarget()
        startAnimation()
    }

    private func updateWing() {
        fade(wing, to: count > 0 && !mode.isExpanded ? 1 : 0, duration: 0.16)
    }

    private func fade(_ view: NSView, to alpha: CGFloat, duration: TimeInterval) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            view.animator().alphaValue = alpha
        }
    }

    private func placeSubviews() {
        let center = metrics.windowSize.width / 2
        tray.frame = NSRect(x: center - metrics.openSize.width / 2, y: 0, width: metrics.openSize.width, height: metrics.openSize.height)
        let width = NotchMetrics.wingWidth(count: max(count, 1))
        wing.frame = NSRect(x: center - metrics.notch.width / 2 - width, y: 0, width: width, height: metrics.notch.height)
    }

    // MARK: Shape animation

    private func retarget() {
        let half = metrics.notch.width / 2
        let wingWidth = NotchMetrics.wingWidth(count: count)
        // Without a physical notch there is nothing to show while the shelf is empty.
        let hidden = !metrics.hasNotch && count == 0
        switch mode {
        case .idle:
            left.target = half + wingWidth
            right.target = half
            height.target = hidden ? 0 : metrics.notch.height
            ear.target = count == 0 ? 0 : 5
            // The marker only takes space on the left; the right side stays exactly the notch.
            rightEar.target = 0
            corner.target = 9
        case .near(let strength, let lean):
            let shift = lean * 10 * strength
            left.target = half + wingWidth + 20 * strength - shift
            right.target = count == 0 ? half + 20 * strength + shift : half
            height.target = (hidden ? metrics.notch.height * strength : metrics.notch.height) + 16 * strength
            ear.target = 7
            rightEar.target = count == 0 ? 7 : 0
            corner.target = 9 + 9 * strength
        case .drop(let pull):
            let edge = metrics.openSize.width / 2
            left.target = edge + max(0, -pull.x) * 10
            right.target = edge + max(0, pull.x) * 10
            height.target = metrics.openSize.height + max(0, pull.y) * 10
            ear.target = 12
            rightEar.target = 12
            corner.target = 28
        case .open:
            left.target = metrics.openSize.width / 2
            right.target = metrics.openSize.width / 2
            height.target = metrics.openSize.height
            ear.target = 12
            rightEar.target = 12
            corner.target = 26
        }
    }

    private func startAnimation() {
        guard window != nil else { finishAnimation(); return }
        guard link == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        let steps = 4
        let dt = min(max(link.targetTimestamp - link.timestamp, 1.0 / 240), 1.0 / 30) / Double(steps)
        // Expanding overshoots a little, collapsing does not.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let damping: CGFloat = reduceMotion ? 42 : (mode == .idle ? 36 : 28)
        for _ in 0..<steps {
            left.step(dt, stiffness: 420, damping: damping)
            right.step(dt, stiffness: 420, damping: damping)
            height.step(dt, stiffness: 420, damping: damping)
            ear.step(dt, stiffness: 420, damping: 42)
            rightEar.step(dt, stiffness: 420, damping: 42)
            corner.step(dt, stiffness: 420, damping: 42)
        }
        if left.isSettled, right.isSettled, height.isSettled, ear.isSettled, rightEar.isSettled, corner.isSettled {
            finishAnimation()
        } else {
            drawShape()
        }
    }

    func finishAnimation() {
        link?.invalidate()
        link = nil
        left.settle(); right.settle(); height.settle(); ear.settle(); rightEar.settle(); corner.settle()
        drawShape()
    }

    private func drawShape() {
        let center = metrics.windowSize.width / 2
        let rect = CGRect(x: center - left.value, y: 0, width: max(0, left.value + right.value), height: max(0, height.value))
        let progress = (height.value - metrics.notch.height) / NotchMetrics.trayHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = Self.path(in: rect, leftEar: max(0, ear.value), rightEar: max(0, rightEar.value), corner: max(0, corner.value))
        shape.path = path
        shape.shadowPath = path
        shape.shadowOpacity = Float(max(0, min(1, progress)) * 0.45)
        CATransaction.commit()
    }

    /// A notch outline: flush with the top edge, flaring outward there and rounded at the bottom.
    private static func path(in rect: CGRect, leftEar: CGFloat, rightEar: CGFloat, corner: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard rect.height > 0.5, rect.width > 0.5 else { return path }
        let e = min(leftEar, rect.height / 2), f = min(rightEar, rect.height / 2)
        let c = min(corner, rect.height - max(e, f), rect.width / 2)
        path.move(to: CGPoint(x: rect.minX - e, y: 0))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: e), control: CGPoint(x: rect.minX, y: 0))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - c))
        path.addQuadCurve(to: CGPoint(x: rect.minX + c, y: rect.maxY), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - c, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - c), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: f))
        path.addQuadCurve(to: CGPoint(x: rect.maxX + f, y: 0), control: CGPoint(x: rect.maxX, y: 0))
        path.closeSubpath()
        return path
    }
}

// MARK: - Marker on the left of the notch

@MainActor
private final class NotchWingView: ShelfLayerView {
    private let picture = CALayer()
    private let symbol = NSImageView()
    private let label = shelfLabel(size: 12, weight: .semibold)

    override init(frame: NSRect) {
        super.init(frame: frame)
        picture.masksToBounds = true
        picture.cornerCurve = .continuous
        layer?.addSublayer(picture)
        symbol.image = symbolImage("tray.full.fill", size: 13, weight: .medium)
        symbol.contentTintColor = .white
        symbol.imageScaling = .scaleNone
        label.textColor = .white
        label.alignment = .center
        addSubview(symbol)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(count: Int, image: NSImage?, isPhoto: Bool) {
        symbol.isHidden = image != nil
        label.stringValue = count > 1 ? (count > 99 ? "99+" : "\(count)") : ""
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.show(image, isPhoto: isPhoto)
        picture.cornerRadius = isPhoto ? 5 : 0
        CATransaction.commit()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 20
        let box = NSRect(x: 9, y: (bounds.height - side) / 2, width: side, height: side)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = box
        CATransaction.commit()
        symbol.frame = box
        let height = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: box.maxX + 1, y: (bounds.height - height) / 2, width: max(0, bounds.width - box.maxX - 1), height: height)
    }
}

// MARK: - Tray

/// The expanded shelf: a header on both sides of the notch and a row of file tiles below it.
@MainActor
final class NotchTrayView: ShelfLayerView {
    struct Entry: Equatable {
        /// `item == nil` is a drop still being received.
        let id: UUID
        let item: ShelfItem?
    }

    var onDrag: ([ShelfItem], NSView, NSEvent) -> Void = { _, _, _ in }
    var onMenu: (ShelfItem?, NSView, NSEvent) -> Void = { _, _, _ in }
    var onRemove: (ShelfItem) -> Void = { _ in }
    var onClear: () -> Void = {}

    private var metrics: NotchMetrics
    private var entries: [Entry] = []
    private var tiles: [UUID: ShelfTileView] = [:]
    private var showsSlot = false

    private let handle = ShelfDragTriggerView()
    private let title = shelfLabel(size: 12, weight: .semibold)
    private var buttons: [ShelfCircleButton] = []
    private let scroll = ShelfRowScrollView()
    private let row = ShelfLayerView()
    private let slot = ShelfSlotView()

    private static let inset: CGFloat = 14
    private static let tile = NSSize(width: 74, height: 88)
    private static let gap: CGFloat = 6

    init(metrics: NotchMetrics) {
        self.metrics = metrics
        super.init(frame: NSRect(origin: .zero, size: metrics.openSize))
        handle.toolTip = "拖动可取出全部文件"
        handle.addSubview(title)
        handle.onDrag = { [weak self] event in
            guard let self else { return }
            self.onDrag(self.items, self.handle, event)
        }
        handle.onRightClick = { [weak self] event in
            guard let self else { return }
            self.onMenu(nil, self.handle, event)
        }
        addSubview(handle)
        buttons = [
            ShelfCircleButton(symbol: "doc.on.doc", help: "拷贝全部") { [weak self] _ in self.map { ShelfActions.copy($0.items) } },
            ShelfCircleButton(symbol: "airplayaudio", help: "隔空投送") { [weak self] _ in self.map { ShelfActions.airDrop($0.items) } },
            ShelfCircleButton(symbol: "trash", help: "清空中转站") { [weak self] _ in self?.onClear() },
            ShelfCircleButton(symbol: "ellipsis", help: "更多操作") { [weak self] event in
                guard let self, let button = self.buttons.last else { return }
                self.onMenu(nil, button, event)
            }
        ]
        buttons.forEach(addSubview)
        scroll.documentView = row
        addSubview(scroll)
        row.addSubview(slot)
        layoutChrome()
        reload([], thumbnails: { _ in nil }, dropPoint: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var items: [ShelfItem] { entries.compactMap(\.item) }

    func setMetrics(_ value: NotchMetrics) {
        metrics = value
        frame.size = value.openSize
        layoutChrome()
        layoutTiles(animated: false)
    }

    /// `dropPoint` (window coordinates) is where new tiles fly in from.
    func reload(_ newEntries: [Entry], thumbnails: (UUID) -> NSImage?, dropPoint: NSPoint?) {
        let hadReceiving = entries.contains { $0.item == nil }
        entries = newEntries
        let ids = Set(newEntries.map(\.id))
        for (id, tile) in tiles where !ids.contains(id) {
            tile.removeFromSuperview()
            tiles[id] = nil
        }
        var fresh: [ShelfTileView] = []
        for entry in newEntries where tiles[entry.id] == nil {
            let tile = ShelfTileView(item: entry.item, thumbnail: thumbnails(entry.id))
            if let item = entry.item {
                tile.onDrag = { [weak self, weak tile] event in if let tile { self?.onDrag([item], tile, event) } }
                tile.onRightClick = { [weak self, weak tile] event in if let tile { self?.onMenu(item, tile, event) } }
                tile.onDoubleClick = { ShelfActions.open([item]) }
                tile.onRemove = { [weak self] in self?.onRemove(item) }
            }
            tiles[entry.id] = tile
            row.addSubview(tile)
            fresh.append(tile)
        }
        title.stringValue = newEntries.isEmpty ? "中转站" : "中转站 · \(newEntries.count) 项"
        buttons.forEach { $0.isHidden = items.isEmpty }
        layoutTiles(animated: true, fresh: Set(fresh.map(ObjectIdentifier.init)))
        if let dropPoint {
            fresh.forEach { $0.flyIn(from: row.convert(dropPoint, from: nil)) }
        } else if !hadReceiving {
            fresh.forEach { $0.flyIn(from: nil) }
        }
    }

    func refreshThumbnail(_ id: UUID, image: NSImage) { tiles[id]?.setThumbnail(image) }

    func setSlotVisible(_ visible: Bool) {
        guard visible != showsSlot else { return }
        showsSlot = visible
        layoutTiles(animated: true)
        if visible { scroll.contentView.scroll(to: .zero) }
    }

    /// The landing slot leans toward the cursor, as if pulled by it.
    func pullSlot(toward pull: CGPoint) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        slot.pull = CGPoint(x: pull.x * 6, y: pull.y * 4)
        CATransaction.commit()
    }

    private func layoutChrome() {
        let w = metrics.openSize.width, header = metrics.notch.height
        let flank = (w - metrics.notch.width) / 2 - 8
        handle.frame = NSRect(x: 0, y: 0, width: flank, height: header)
        let titleHeight = ceil(title.intrinsicContentSize.height)
        title.textColor = NSColor.white.withAlphaComponent(0.9)
        title.frame = NSRect(x: 18, y: (header - titleHeight) / 2 + 1, width: max(0, flank - 18), height: titleHeight)
        var x = w - 16
        for button in buttons.reversed() {
            x -= 22
            button.frame = NSRect(x: x, y: (header - 22) / 2 + 1, width: 22, height: 22)
            x -= 3
        }
        scroll.frame = NSRect(x: 8, y: header + 8, width: w - 16, height: Self.tile.height)
    }

    private func layoutTiles(animated: Bool, fresh: Set<ObjectIdentifier> = []) {
        let visible = scroll.bounds.width
        let slotIsWide = entries.isEmpty
        slot.isHidden = !showsSlot && !slotIsWide
        slot.isTargeted = showsSlot
        slot.frame = NSRect(x: Self.inset - 8, y: 0, width: slotIsWide ? visible - (Self.inset - 8) * 2 : Self.tile.width, height: Self.tile.height)

        var x = Self.inset - 8 + (showsSlot && !slotIsWide ? Self.tile.width + Self.gap : 0)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            for entry in entries {
                guard let tile = tiles[entry.id] else { continue }
                let frame = NSRect(origin: NSPoint(x: x, y: 0), size: Self.tile)
                if animated && !fresh.contains(ObjectIdentifier(tile)) { tile.animator().frame = frame } else { tile.frame = frame }
                x += Self.tile.width + Self.gap
            }
        }
        row.frame = NSRect(x: 0, y: 0, width: max(visible, x), height: Self.tile.height)
    }
}

/// Scrolls sideways, also with an ordinary mouse wheel.
@MainActor
private final class ShelfRowScrollView: NSScrollView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        contentView.drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .allowed
    }
    required init?(coder: NSCoder) { fatalError() }

    override func scrollWheel(with event: NSEvent) {
        guard !event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0, let document = documentView else {
            super.scrollWheel(with: event)
            return
        }
        let limit = max(0, document.frame.width - contentView.bounds.width)
        let x = min(limit, max(0, contentView.bounds.origin.x - event.scrollingDeltaY * 24))
        contentView.scroll(to: NSPoint(x: x, y: 0))
        reflectScrolledClipView(contentView)
    }
}

/// Dashed landing area.
@MainActor
private final class ShelfSlotView: ShelfLayerView {
    private let dash = CAShapeLayer()
    private let icon = NSImageView()
    private let label = shelfLabel(size: 11, weight: .medium)

    var isTargeted = false { didSet { if isTargeted != oldValue { refreshColors(); needsLayout = true } } }
    var pull: CGPoint = .zero {
        didSet { layer?.sublayerTransform = CATransform3DMakeTranslation(pull.x, pull.y, 0) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        dash.lineWidth = 1.5
        dash.lineDashPattern = [5, 4]
        layer?.addSublayer(dash)
        icon.image = symbolImage("tray.and.arrow.down.fill", size: 20)
        icon.imageScaling = .scaleNone
        label.alignment = .center
        addSubview(icon)
        addSubview(label)
        refreshColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func applyColors() {
        let tint = isTargeted ? NSColor.controlAccentColor : NSColor.white.withAlphaComponent(0.45)
        dash.strokeColor = tint.cgColor
        dash.fillColor = NSColor.controlAccentColor.withAlphaComponent(isTargeted ? 0.18 : 0).cgColor
        icon.contentTintColor = isTargeted ? .white : tint
        label.textColor = isTargeted ? .white : tint
        label.stringValue = isTargeted ? "松开放入" : "把文件拖到这里"
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dash.frame = bounds
        // Room to lean toward the cursor without being clipped.
        dash.path = CGPath(roundedRect: bounds.insetBy(dx: 5, dy: 5), cornerWidth: 14, cornerHeight: 14, transform: nil)
        CATransaction.commit()
        icon.frame = NSRect(x: 0, y: bounds.midY - 26, width: bounds.width, height: 28)
        label.frame = NSRect(x: 0, y: bounds.midY + 6, width: bounds.width, height: 16)
    }
}

@MainActor
private final class ShelfTileView: ShelfDragTriggerView {
    var onRemove: () -> Void = {}

    private let isPhoto: Bool
    private let picture = CALayer()
    private let label = shelfLabel(size: 10, weight: .medium)
    private var spinner: NSProgressIndicator?
    private var removeButton: ShelfCircleButton?
    private var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            removeButton?.isHidden = !hovering
            refreshColors()
        }
    }

    init(item: ShelfItem?, thumbnail: NSImage?) {
        isPhoto = item?.isImage == true
        super.init(frame: .zero)
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        picture.cornerCurve = .continuous
        picture.cornerRadius = isPhoto || item == nil ? 9 : 0
        picture.masksToBounds = true
        layer?.addSublayer(picture)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.textColor = NSColor.white.withAlphaComponent(0.85)
        label.stringValue = item?.name ?? "接收中…"
        toolTip = item?.name
        addSubview(label)
        if item == nil {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            addSubview(spinner)
            self.spinner = spinner
        } else {
            let button = ShelfCircleButton(symbol: "xmark", help: "从中转站移除", filled: true) { [weak self] _ in self?.onRemove() }
            button.isHidden = true
            addSubview(button)
            removeButton = button
        }
        setThumbnail(thumbnail)
        refreshColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setThumbnail(_ image: NSImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.show(image, isPhoto: isPhoto)
        picture.backgroundColor = image == nil ? NSColor.white.withAlphaComponent(0.1).cgColor : nil
        CATransaction.commit()
    }

    /// Springs into place, from the drop position if there is one.
    func flyIn(from point: NSPoint?) {
        guard let layer else { return }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        // AppKit anchors view layers at a corner, so scale around the middle explicitly.
        let half = CGPoint(x: bounds.width * (0.5 - layer.anchorPoint.x), y: bounds.height * (0.5 - layer.anchorPoint.y))
        let start = point.map { CGPoint(x: $0.x - center.x, y: $0.y - center.y) } ?? .zero
        let scale: CGFloat = point == nil ? 0.7 : 1.25
        var from = CATransform3DMakeTranslation(start.x + half.x, start.y + half.y, 0)
        from = CATransform3DScale(from, scale, scale, 1)
        from = CATransform3DTranslate(from, -half.x, -half.y, 0)
        let move = CASpringAnimation(keyPath: "transform")
        move.fromValue = from
        move.toValue = CATransform3DIdentity
        move.stiffness = 300
        move.damping = 24
        move.duration = move.settlingDuration
        layer.add(move, forKey: "flyIn")
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.15
        layer.add(fade, forKey: "fadeIn")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit === removeButton ? hit : self
    }

    override func applyColors() {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(hovering ? 0.12 : 0).cgColor
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 56
        let box = NSRect(x: (bounds.width - side) / 2, y: 6, width: side, height: side)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = box
        CATransaction.commit()
        spinner?.frame = NSRect(x: box.midX - 8, y: box.midY - 8, width: 16, height: 16)
        label.frame = NSRect(x: 4, y: box.maxY + 5, width: bounds.width - 8, height: 14)
        removeButton?.frame = NSRect(x: box.maxX - 13, y: 1, width: 20, height: 20)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}

// MARK: - Shared pieces

@MainActor
class ShelfLayerView: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    final func refreshColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance { self.applyColors() }
        CATransaction.commit()
    }

    func applyColors() {}
}

/// Starts a drag after a small movement; also handles right click and double click.
@MainActor
private class ShelfDragTriggerView: ShelfLayerView {
    var onDrag: ((NSEvent) -> Void)?
    var onRightClick: ((NSEvent) -> Void)?
    var onDoubleClick: (() -> Void)?
    private var downPoint: NSPoint?

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) != nil ? self : nil }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            downPoint = nil
            onDoubleClick?()
        } else {
            downPoint = event.locationInWindow
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = downPoint, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        downPoint = nil
        onDrag?(event)
    }
    override func mouseUp(with event: NSEvent) { downPoint = nil }
    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }
}

@MainActor
private final class ShelfCircleButton: ShelfLayerView {
    private let imageView = NSImageView()
    private let filled: Bool
    private let action: (NSEvent) -> Void
    private var hovering = false { didSet { if hovering != oldValue { refreshColors() } } }

    init(symbol: String, help: String, filled: Bool = false, action: @escaping (NSEvent) -> Void) {
        self.filled = filled
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        imageView.image = symbolImage(symbol, size: filled ? 9 : 11, weight: filled ? .bold : .semibold)
        imageView.imageScaling = .scaleNone
        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)
        toolTip = help
        setAccessibilityElement(true)
        setAccessibilityLabel(help)
        setAccessibilityRole(.button)
        refreshColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
    override func applyColors() {
        let background = filled ? NSColor(white: hovering ? 0.45 : 0.3, alpha: 1) : NSColor.white.withAlphaComponent(hovering ? 0.2 : 0)
        layer?.backgroundColor = background.cgColor
        imageView.contentTintColor = NSColor.white.withAlphaComponent(hovering || filled ? 1 : 0.75)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) != nil ? self : nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action(event) }
    }
}

@MainActor
private func shelfLabel(size: CGFloat, weight: NSFont.Weight) -> NSTextField {
    let label = NSTextField(labelWithString: "")
    label.font = .systemFont(ofSize: size, weight: weight)
    label.lineBreakMode = .byTruncatingTail
    return label
}

private func symbolImage(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight))
}

private extension CALayer {
    /// Photos fill the box, file icons fit inside it.
    func show(_ image: NSImage?, isPhoto: Bool) {
        contentsGravity = isPhoto ? .resizeAspectFill : .resizeAspect
        contents = image?.layerContents(forContentsScale: 2)
    }
}
