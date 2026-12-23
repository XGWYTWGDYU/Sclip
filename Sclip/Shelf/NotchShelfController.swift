import AppKit
import Combine

/// The file shelf that lives in the notch: drag something close and the notch reaches for it, drop it in, and pull it
/// out again later.
///
/// Two windows share the work. `canvas` draws and handles clicks but never takes part in incoming drags. `catcher` is
/// invisible and is the only drag destination. The dragged item's own preview is never read, scaled or replaced: that
/// needs round trips to the source app and the window server on every enter and exit, which is what made images dragged
/// from Chrome stutter. All feedback is drawn by the notch instead.
@MainActor
final class NotchShelfController: NSObject {
    static let shared = NotchShelfController()

    private let model = ShelfModel()
    private lazy var receiver = ShelfDropReceiver(model: model)
    private let monitor = ShelfDragMonitor()
    private let contextMenu = ShelfContextMenu()
    private var cancellables: Set<AnyCancellable> = []

    private var metrics: NotchMetrics?
    private var canvas: NotchPanel?
    private var catcher: NotchPanel?
    private var view: NotchShelfView?

    private var mode: NotchMode = .idle
    /// A drag from any app is in progress.
    private var isDragActive = false
    /// The drag in progress was started from this shelf; its item IDs.
    private var outgoing: Set<UUID>?
    private var isMenuOpen = false
    private var dropPoint: NSPoint?

    private var hoverTask: Task<Void, Never>?
    private var openWatch: Timer?
    private var holdOpenUntil: TimeInterval = 0
    private var lastInside: TimeInterval = 0

    /// The shelf's window while its tray is open, so screenshots can include it.
    var expandedWindow: NSWindow? { mode.isExpanded ? canvas : nil }

    // MARK: Lifecycle

    func start() {
        model.onChange = { [weak self] in self?.modelChanged() }
        model.onThumbnailReady = { [weak self] id, image in
            self?.view?.tray.refreshThumbnail(id, image: image)
            self?.updateMarker()
        }
        monitor.onBegan = { [weak self] in self?.dragBegan() }
        monitor.onMoved = { [weak self] point in self?.dragMoved(to: point) }
        monitor.onEnded = { [weak self] in self?.dragEnded() }
        monitor.onMouseDown = { [weak self] point in self?.mousePressed(at: point) }
        Preferences.shared.$shelfEnabled.removeDuplicates().sink { [weak self] enabled in
            enabled ? self?.show() : self?.hide()
        }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.screensChanged() }.store(in: &cancellables)
    }

    func stop() {
        cancellables.removeAll()
        hide()
    }

    func toggle() {
        if !Preferences.shared.shelfEnabled { Preferences.shared.shelfEnabled = true }
        if mode == .open { collapse() } else { open(holdFor: model.isEmpty ? 3 : 8) }
    }

    private func show() {
        guard canvas == nil, let screen = Self.targetScreen else { return }
        let metrics = NotchMetrics(screen: screen)
        self.metrics = metrics

        let view = NotchShelfView(metrics: metrics)
        view.tray.onDrag = { [weak self] items, source, event in self?.beginDragOut(items, from: source, event: event) }
        view.tray.onMenu = { [weak self] item, source, event in self?.showMenu(for: item, in: source, event: event) }
        view.tray.onRemove = { [weak self] item in self?.model.remove(ids: [item.id]) }
        view.tray.onClear = { [weak self] in self?.model.clear() }
        self.view = view

        let canvas = NotchPanel(content: view, frame: metrics.windowRect, level: .mainMenu + 3)
        canvas.ignoresMouseEvents = true
        self.canvas = canvas

        let target = NotchDropCatcher()
        target.controller = self
        let catcher = NotchPanel(content: target, frame: metrics.pillRect(count: 0), level: .mainMenu + 4)
        // Practically invisible, but painted, so the window server always hands events and drags to this window.
        catcher.backgroundColor = NSColor.black.withAlphaComponent(0.02)
        self.catcher = catcher

        canvas.orderFrontRegardless()
        catcher.orderFrontRegardless()
        monitor.start()
        modelChanged()
    }

    private func hide() {
        monitor.stop()
        hoverTask?.cancel()
        stopWatching()
        mode = .idle
        isDragActive = false
        view?.finishAnimation()
        canvas?.orderOut(nil)
        catcher?.orderOut(nil)
        canvas = nil
        catcher = nil
        view = nil
    }

    /// The built-in display's notch, or the menu bar display when there is none.
    private static var targetScreen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens.first
    }

    private func screensChanged() {
        guard let canvas, let screen = Self.targetScreen else { return }
        let metrics = NotchMetrics(screen: screen)
        guard metrics != self.metrics else { return }
        self.metrics = metrics
        canvas.setFrame(metrics.windowRect, display: true)
        view?.setMetrics(metrics)
        updateWindows()
    }

    // MARK: State

    private func setMode(_ value: NotchMode) {
        let old = mode
        mode = value
        view?.setMode(value)
        if old.isDrop != value.isDrop { view?.tray.setSlotVisible(value.isDrop) }
        if (old == .open) != (value == .open) {
            if value == .open { startWatching() } else { stopWatching() }
        }
        // Moving along inside one state changes no window, so dragging over the shelf stays free of window server work.
        if old.isDrop != value.isDrop || old.isExpanded != value.isExpanded { updateWindowsSoon() }
    }

    /// Never resize the drag destination from inside one of its own drag callbacks.
    private func updateWindowsSoon() {
        DispatchQueue.main.async { [weak self] in self?.updateWindows() }
    }

    private func updateWindows() {
        guard let metrics, let canvas, let catcher else { return }
        let isIncoming = isDragActive && outgoing == nil
        canvas.ignoresMouseEvents = mode != .open
        var frame: NSRect
        if mode.isExpanded {
            frame = metrics.openRect.insetBy(dx: -16, dy: 0)
            frame.origin.y -= 16
            frame.size.height += 16
        } else {
            frame = metrics.pillRect(count: model.count)
            if isIncoming {
                // The magnetic zone: a drag snaps in before it actually touches the notch.
                frame = frame.insetBy(dx: -36, dy: 0)
                frame.origin.y -= 24
                frame.size.height += 24
            }
        }
        frame.size.height += 4 // Past the screen edge, so the topmost row of pixels counts too.
        if catcher.frame != frame { catcher.setFrame(frame, display: true) }
        // Step aside for clicks on the open tray, and where there is no notch and nothing to show.
        catcher.ignoresMouseEvents = (mode == .open && !isIncoming) || (!metrics.hasNotch && model.isEmpty && !isIncoming && !mode.isDrop)
    }

    private func modelChanged() {
        let entries = model.receiving.map { NotchTrayView.Entry(id: $0, item: nil) } + model.items.map { .init(id: $0.id, item: $0) }
        view?.tray.reload(entries, thumbnails: model.thumbnail(for:), dropPoint: dropPoint)
        updateMarker()
        updateWindowsSoon()
        if model.isEmpty, mode == .open, outgoing == nil { collapse() }
    }

    private func updateMarker() {
        let newest = model.items.first
        view?.setCount(model.count, marker: (newest.flatMap { model.thumbnail(for: $0.id) }, newest?.isImage == true))
    }

    // MARK: Open and close

    private func open(holdFor seconds: TimeInterval) {
        guard canvas != nil else { return }
        hoverTask?.cancel()
        holdOpenUntil = ProcessInfo.processInfo.systemUptime + seconds
        setMode(.open)
    }

    private func collapse() {
        hoverTask?.cancel()
        setMode(.idle)
    }

    fileprivate func pointerEnteredPill() {
        guard mode == .idle, !model.isEmpty, NSEvent.pressedMouseButtons == 0 else { return }
        hoverTask?.cancel()
        hoverTask = Task { [weak self] in
            // Passing by on the way to the menu bar should not open it.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.mode == .idle, NSEvent.pressedMouseButtons == 0 else { return }
            self.open(holdFor: 0.3)
        }
    }

    fileprivate func pointerExitedPill() { hoverTask?.cancel() }

    fileprivate func pillClicked() {
        if mode == .idle { open(holdFor: model.isEmpty ? 3 : 0.3) }
    }

    private func mousePressed(at point: NSPoint) {
        guard mode == .open, !isMenuOpen, let metrics, !metrics.openRect.contains(point), !SystemScreenshot.isActive else { return }
        collapse()
    }

    /// Closes the tray once the pointer has left it.
    private func startWatching() {
        stopWatching()
        lastInside = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        openWatch = timer
    }

    private func stopWatching() {
        openWatch?.invalidate()
        openWatch = nil
    }

    private func watchPointer() {
        guard let metrics else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let isInside = metrics.openRect.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
        if isInside || isMenuOpen || isDragActive || outgoing != nil {
            lastInside = now
        } else if now > max(lastInside + 0.35, holdOpenUntil) {
            // Stay open for a screenshot: while its shortcut is held down, and while an area is being selected.
            if NSEvent.modifierFlags.isSuperset(of: [.command, .shift]) || SystemScreenshot.isActive { lastInside = now } else { collapse() }
        }
    }

    // MARK: Drags anywhere on screen

    private func dragBegan() {
        isDragActive = true
        hoverTask?.cancel()
        updateWindows()
    }

    private func dragMoved(to point: NSPoint) {
        guard let metrics else { return }
        if outgoing != nil {
            // Get out of the way once the file has left the tray.
            if mode == .open, !metrics.openRect.insetBy(dx: -20, dy: -20).contains(point) { collapse() }
            return
        }
        switch mode {
        case .idle, .near:
            let pill = metrics.pillRect(count: model.count)
            let dx = max(pill.minX - point.x, 0, point.x - pill.maxX)
            let dy = max(pill.minY - point.y, 0)
            let reach: CGFloat = 170
            let closeness = max(0, 1 - hypot(dx, dy) / reach)
            guard closeness > 0 else {
                if mode != .idle { setMode(.idle) }
                return
            }
            let lean = max(-1, min(1, (point.x - pill.midX) / reach))
            setMode(.near(strength: closeness * closeness * (3 - 2 * closeness), lean: lean))
        case .drop:
            guard metrics.openRect.insetBy(dx: -40, dy: -40).contains(point) else { setMode(.idle); return }
            setMode(.drop(pull: pull(toward: point)))
        case .open:
            break
        }
    }

    private func dragEnded() {
        isDragActive = false
        if case .near = mode { setMode(.idle) }
        updateWindowsSoon()
        // The button can be seen released before the drop itself is delivered, so `.drop` is left for that to finish.
        if mode.isDrop {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.mode.isDrop, !self.isDragActive else { return }
                self.collapse()
            }
        }
    }

    private func pull(toward point: NSPoint) -> CGPoint {
        guard let rect = metrics?.openRect else { return .zero }
        return CGPoint(x: max(-1, min(1, (point.x - rect.midX) / (rect.width / 2))),
                       y: max(-1, min(1, (rect.midY - point.y) / (rect.height / 2))))
    }

    // MARK: Drags over the shelf

    fileprivate func isOwnDrag(_ info: any NSDraggingInfo) -> Bool { (info.draggingSource as AnyObject?) === self }

    fileprivate func dropEntered() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        setMode(.drop(pull: pull(toward: NSEvent.mouseLocation)))
    }

    fileprivate func dropExited() {
        guard mode.isDrop else { return }
        // Growing the catcher under the cursor may report a brief exit; `dragMoved` handles a real one.
        if isDragActive, catcher?.frame.insetBy(dx: 1, dy: 1).contains(NSEvent.mouseLocation) == true { return }
        setMode(.idle)
    }

    fileprivate func performDrop(_ pasteboard: NSPasteboard) -> Bool {
        dropPoint = canvas?.convertPoint(fromScreen: NSEvent.mouseLocation)
        defer { dropPoint = nil }
        // Leave the slot first, so the tile lands in the position the slot had.
        open(holdFor: 1.6)
        guard receiver.receive(from: pasteboard) else {
            collapse()
            return false
        }
        if Preferences.shared.shelfSoundEnabled { NSSound(named: "Tink")?.play() }
        return true
    }

    // MARK: Dragging out

    private func beginDragOut(_ items: [ShelfItem], from source: NSView, event: NSEvent) {
        guard outgoing == nil else { return }
        let missing = items.filter { !$0.existsOnDisk }
        if !missing.isEmpty {
            Toast.shared.error("原文件已被删除或无法访问")
            model.remove(ids: Set(missing.map(\.id)), deleteManagedFiles: false)
        }
        let valid = items.filter(\.existsOnDisk)
        guard !valid.isEmpty else { return }

        let cursor = source.convert(event.locationInWindow, from: nil)
        let dragged: [NSDraggingItem] = valid.enumerated().map { index, item in
            let draggingItem = NSDraggingItem(pasteboardWriter: item.resolvedURL as NSURL)
            // Only the small thumbnail that is already in memory: nothing is decoded while a drag starts.
            let image = model.thumbnail(for: item.id) ?? NSImage(systemSymbolName: "doc.fill", accessibilityDescription: nil) ?? NSImage()
            let scale = 60 / max(image.size.width, image.size.height, 1)
            let size = NSSize(width: max(12, image.size.width * scale), height: max(12, image.size.height * scale))
            let offset = CGFloat(min(index, 3)) * 4
            draggingItem.setDraggingFrame(NSRect(x: cursor.x - size.width / 2 + offset, y: cursor.y - size.height / 2 + offset,
                                                 width: size.width, height: size.height), contents: image)
            return draggingItem
        }
        outgoing = Set(valid.map(\.id))
        source.beginDraggingSession(with: dragged, event: event, source: self)
    }

    private func dragOutEnded(_ operation: NSDragOperation) {
        let ids = outgoing ?? []
        outgoing = nil
        if !operation.isEmpty, Preferences.shared.shelfRemoveAfterDrag {
            // The receiving app may read the files much later (web uploads), so copies stay until the next launch.
            model.remove(ids: ids, deleteManagedFiles: false)
        }
        updateWindowsSoon()
    }

    // MARK: Menu

    private func showMenu(for item: ShelfItem?, in source: NSView, event: NSEvent) {
        let menu = contextMenu.build(
            targetItems: item.map { [$0] } ?? model.items,
            allItems: model.items,
            singleItem: item,
            onRemove: { [weak self] removed in self?.model.remove(ids: Set(removed.map(\.id))) },
            onClearAll: { [weak self] in self?.model.clear() }
        )
        guard !menu.items.isEmpty else { return }
        isMenuOpen = true
        menu.popUp(positioning: nil, at: source.convert(event.locationInWindow, from: nil), in: source)
        isMenuOpen = false
    }
}

extension NotchShelfController: NSDraggingSource {
    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .move, .link, .generic] : [.copy]
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        Task { @MainActor in self.dragOutEnded(operation) }
    }
}

// MARK: - Windows

/// Borderless, never takes focus, stays above the menu bar on every space.
final class NotchPanel: NSPanel {
    init(content: NSView, frame: NSRect, level: NSWindow.Level) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        appearance = NSAppearance(named: .darkAqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.level = level
        ignoresMouseEvents = false
        contentView = content
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// Allows covering the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private func + (level: NSWindow.Level, offset: Int) -> NSWindow.Level { NSWindow.Level(rawValue: level.rawValue + offset) }

/// The only drag destination. Its callbacks touch nothing but type names and the operation mask.
@MainActor
private final class NotchDropCatcher: NSView {
    weak var controller: NotchShelfController?
    private var isAccepting = false

    init() {
        super.init(frame: .zero)
        registerForDraggedTypes(ShelfDropReceiver.acceptedTypes)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func operation(for sender: any NSDraggingInfo) -> NSDragOperation {
        let mask = sender.draggingSourceOperationMask
        return [.copy, .generic, .link, .move].first { mask.contains($0) } ?? .copy
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let controller, !controller.isOwnDrag(sender) else { return [] }
        isAccepting = true
        controller.dropEntered()
        return operation(for: sender)
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        isAccepting ? operation(for: sender) : []
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { leave() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { leave() }

    private func leave() {
        guard isAccepting else { return }
        isAccepting = false
        controller?.dropExited()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        sender.animatesToDestination = false
        return isAccepting
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isAccepting = false
        return controller?.performDrop(sender.draggingPasteboard) ?? false
    }

    // MARK: Pointer

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { controller?.pointerEnteredPill() }
    override func mouseExited(with event: NSEvent) { controller?.pointerExitedPill() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { controller?.pillClicked() }
}
