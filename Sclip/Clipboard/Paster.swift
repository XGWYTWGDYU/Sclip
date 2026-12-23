import AppKit
import ApplicationServices
import Carbon

/// Delivers a paste into whatever text field the user was typing in before the clipboard panel opened.
///
/// A synthetic ⌘V only works if, at the moment it is posted, the window server routes keyboard input to the
/// target field and no stray modifiers are down. So instead of a fixed delay this:
/// 1. hands focus back to the target app (re-activating it if Sclip became active),
/// 2. waits until the target is frontmost, no Sclip window is key, and the user has let go of
///    Shift/Option/Control (Return⇧ and ⌘1–9 are pressed while the panel is open),
/// 3. posts ⌘V with the key code that types "v" in the current layout, with explicit ⌘ key events
///    for apps that track modifier keys themselves (remote desktops, VMs, Java),
/// 4. falls back to inserting text through Accessibility when synthetic keys are blocked by Secure Input.
@MainActor
enum Paster {
    enum Outcome { case pasted, insertedViaAccessibility, blockedBySecureInput, targetGone }

    static func paste(into target: NSRunningApplication?, fallbackText: String?, completion: @escaping (Outcome) -> Void) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let target = target.flatMap { $0.isTerminated || $0.processIdentifier == ownPID ? nil : $0 }
        if let target, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier || NSApp.isActive {
            if NSApp.isActive { NSApp.yieldActivation(to: target) }
            target.activate()
        }
        let deadline = Date().addingTimeInterval(0.8)
        var settledSince: Date?
        func attempt() {
            if let target, target.isTerminated { completion(.targetGone); return }
            let ready = isReady(target: target)
            if ready { settledSince = settledSince ?? Date() } else { settledSince = nil }
            // Focus changes reach the window server a beat after the app switch is reported; hold it for ~40 ms.
            let settled = settledSince.map { Date().timeIntervalSince($0) >= 0.04 } ?? false
            guard settled || Date() >= deadline else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: attempt)
                return
            }
            completion(deliver(target: target, fallbackText: fallbackText))
        }
        attempt()
    }

    private static func isReady(target: NSRunningApplication?) -> Bool {
        if NSApp.windows.contains(where: { $0.isKeyWindow && $0.isVisible }) && target != nil { return false }
        if let target, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier { return false }
        let held = CGEventSource.flagsState(.combinedSessionState).intersection([.maskShift, .maskAlternate, .maskControl])
        return held.isEmpty
    }

    private static func deliver(target: NSRunningApplication?, fallbackText: String?) -> Outcome {
        if IsSecureEventInputEnabled() {
            // Synthetic key events are dropped system-wide while any app holds Secure Input.
            if let fallbackText, let target, insertViaAccessibility(fallbackText, pid: target.processIdentifier) { return .insertedViaAccessibility }
            return .blockedBySecureInput
        }
        postCommandV()
        return .pasted
    }

    // MARK: Key events

    static func postCommandV() {
        let source = CGEventSource(stateID: .privateState)
        // Keep the user's own mouse/keyboard live while our events are in flight.
        source?.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitSystemDefinedEvents], state: .eventSuppressionStateSuppressionInterval)
        let command: CGKeyCode = 55
        let v = keyCode(for: "v") ?? 9
        // 0x08 is the left-⌘ device bit; some apps check it rather than the generic ⌘ flag.
        let flags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x08)
        let events: [(CGKeyCode, Bool, CGEventFlags)] = [(command, true, flags), (v, true, flags), (v, false, flags), (command, false, [])]
        for (key, down, flags) in events {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cgSessionEventTap)
        }
    }

    /// The key code that produces `character` with ⌘ held in the current keyboard layout (Dvorak, AZERTY, …).
    /// With an input method such as Pinyin active, this reads the ASCII layout it types through.
    private static func keyCode(for character: Character) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        let target = String(character)
        return data.withUnsafeBytes { raw -> CGKeyCode? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            let commandState = UInt32((cmdKey >> 8) & 0xFF)
            for code in 0..<128 {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), commandState, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
                if status == noErr, length > 0, String(utf16CodeUnits: chars, count: length).lowercased() == target { return CGKeyCode(code) }
            }
            return nil
        }
    }

    // MARK: Accessibility fallback

    /// Replaces the focused field's selection with `text`. Used only when key events cannot get through;
    /// it skips password fields and works for plain text only.
    private static func insertViaAccessibility(_ text: String, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let element = focused as! AXUIElement
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        if (subrole as? String) == (kAXSecureTextFieldSubrole as String) { return false }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }
}
