import AppKit

/// Triggers Circle to Search when the user holds the Fn / Globe key alone for ~0.42s.
/// Short taps (input source / emoji) and Fn+key combos (Fn+Delete, Fn+F-keys, etc.) are unaffected.
@MainActor
final class FnHoldTrigger {
    static let shared = FnHoldTrigger()

    var onTrigger: (() -> Void)?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var holdTask: Task<Void, Never>?
    private var fnHeld = false
    private let holdDurationNanoseconds: UInt64 = 420_000_000

    func start() {
        guard globalMonitor == nil, localMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }
    }

    func stop() {
        cancelHold()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func handle(_ event: NSEvent) {
        if Preferences.shared.isRecordingShortcut {
            cancelHold()
            return
        }
        if event.type == .keyDown {
            // Any key pressed while holding Fn (e.g. Fn+Delete, Fn+Arrow, Fn+F1) cancels the hold.
            cancelHold()
            return
        }
        guard event.type == .flagsChanged else { return }
        let relevant: NSEvent.ModifierFlags = [.function, .command, .option, .control, .shift]
        let active = event.modifierFlags.intersection(relevant)

        if active == [.function] {
            guard !fnHeld else { return }
            fnHeld = true
            holdTask?.cancel()
            holdTask = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: self.holdDurationNanoseconds)
                guard !Task.isCancelled, self.fnHeld else { return }
                self.fnHeld = false
                self.holdTask = nil
                self.onTrigger?()
            }
        } else {
            cancelHold()
        }
    }

    private func cancelHold() {
        fnHeld = false
        holdTask?.cancel()
        holdTask = nil
    }
}
