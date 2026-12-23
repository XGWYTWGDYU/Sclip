import AppKit

/// Notices system-wide drag sessions so the notch can react before the drag reaches it.
/// Reads only the drag pasteboard's change count and the cursor position, never the source app's data.
@MainActor
final class ShelfDragMonitor {
    var onBegan: () -> Void = {}
    var onMoved: (NSPoint) -> Void = { _ in }
    var onEnded: () -> Void = {}
    var onMouseDown: (NSPoint) -> Void = { _ in }

    private var monitors: [Any] = []
    private var timer: Timer?
    private var isDragging = false
    /// Change count while no button was down; a different value during a press means a drag has started.
    private var idleChangeCount = 0

    func start() {
        guard monitors.isEmpty else { return }
        idleChangeCount = NSPasteboard(name: .drag).changeCount
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }) { monitors.append(local) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        finish()
    }

    private func handle(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            onMouseDown(NSEvent.mouseLocation)
            schedule(interval: 1.0 / 30)
        } else {
            finish()
        }
    }

    /// Runs only while the button is held: apps in a drag loop stop producing global mouse events.
    private func schedule(interval: TimeInterval) {
        timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard NSEvent.pressedMouseButtons & 1 != 0 else { finish(); return }
        if !isDragging {
            guard NSPasteboard(name: .drag).changeCount != idleChangeCount else { return }
            isDragging = true
            schedule(interval: 1.0 / 60)
            onBegan()
        }
        onMoved(NSEvent.mouseLocation)
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        idleChangeCount = NSPasteboard(name: .drag).changeCount
        if isDragging {
            isDragging = false
            onEnded()
        }
    }
}
