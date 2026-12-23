import AppKit
import Carbon

enum ShortcutGroup: String, CaseIterable {
    case capture, translation, clipboard, shelf
}

enum ShortcutAction: String, CaseIterable, Identifiable {
    case captureArea, captureHub, captureWindow, captureFrontWindow, scrollCapture, recordScreen, ocrCopy, circleSearch
    case clipboardHistory
    case openShelf
    case translateInput, translateSelection, translateScreenshot

    var id: String { rawValue }
    var identifier: UInt32 { UInt32(Self.allCases.firstIndex(of: self)! + 1) }
    var group: ShortcutGroup {
        switch self {
        case .captureArea, .captureHub, .captureWindow, .captureFrontWindow, .scrollCapture, .recordScreen, .ocrCopy, .circleSearch: return .capture
        case .clipboardHistory: return .clipboard
        case .openShelf: return .shelf
        default: return .translation
        }
    }
    var title: String {
        switch self {
        case .captureArea: return "区域截图"
        case .captureHub: return "截图工作台"
        case .captureWindow: return "选择窗口截图"
        case .captureFrontWindow: return "截取最前面的窗口"
        case .scrollCapture: return "长截图（滚动截图）"
        case .recordScreen: return "屏幕录制"
        case .clipboardHistory: return "剪贴板历史"
        case .openShelf: return "打开中转站"
        case .translateInput: return "输入翻译"
        case .translateSelection: return "划词翻译"
        case .translateScreenshot: return "截图翻译"
        case .ocrCopy: return "识别文字（OCR）"
        case .circleSearch: return "圈选搜索（长按 Fn）"
        }
    }
    var symbol: String {
        switch self {
        case .captureArea: return "rectangle.dashed"
        case .captureHub: return "viewfinder"
        case .captureWindow: return "macwindow"
        case .captureFrontWindow: return "macwindow.on.rectangle"
        case .scrollCapture: return "arrow.up.and.down.text.horizontal"
        case .recordScreen: return "record.circle"
        case .clipboardHistory: return "list.clipboard"
        case .openShelf: return "tray.and.arrow.down"
        case .translateInput: return "character.bubble"
        case .translateSelection: return "text.cursor"
        case .translateScreenshot: return "text.viewfinder"
        case .ocrCopy: return "doc.text.viewfinder"
        case .circleSearch: return "sparkle.magnifyingglass"
        }
    }
}

struct KeyboardShortcut: Codable, Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let key: String

    var display: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }
    func matches(_ other: KeyboardShortcut) -> Bool { keyCode == other.keyCode && modifiers == other.modifiers }

    var menuModifiers: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        return flags
    }

    /// The character NSMenuItem needs to display this shortcut.
    var menuKeyEquivalent: String? {
        func function(_ key: Int) -> String { String(Character(UnicodeScalar(UInt32(key))!)) }
        switch key {
        case "Space": return " "
        case "↩": return "\r"
        case "⌤": return "\u{3}"
        case "⇥": return "\t"
        case "⌫": return "\u{8}"
        case "←": return function(NSLeftArrowFunctionKey)
        case "→": return function(NSRightArrowFunctionKey)
        case "↑": return function(NSUpArrowFunctionKey)
        case "↓": return function(NSDownArrowFunctionKey)
        default:
            if key.hasPrefix("F"), let number = Int(key.dropFirst()), (1...12).contains(number) { return function(NSF1FunctionKey + number - 1) }
            return key.count == 1 ? key.lowercased() : nil
        }
    }

    static let defaults: [String: KeyboardShortcut] = [
        ShortcutAction.captureArea.rawValue: .init(keyCode: 22, modifiers: UInt32(cmdKey | shiftKey), key: "6"),
        ShortcutAction.captureHub.rawValue: .init(keyCode: 18, modifiers: UInt32(cmdKey | shiftKey), key: "1"),
        ShortcutAction.captureWindow.rawValue: .init(keyCode: 19, modifiers: UInt32(cmdKey | shiftKey), key: "2"),
        ShortcutAction.captureFrontWindow.rawValue: .init(keyCode: 26, modifiers: UInt32(cmdKey | shiftKey), key: "7"),
        ShortcutAction.scrollCapture.rawValue: .init(keyCode: 25, modifiers: UInt32(cmdKey | shiftKey), key: "9"),
        ShortcutAction.recordScreen.rawValue: .init(keyCode: 28, modifiers: UInt32(cmdKey | shiftKey), key: "8"),
        ShortcutAction.clipboardHistory.rawValue: .init(keyCode: 9, modifiers: UInt32(cmdKey | shiftKey), key: "V"),
        ShortcutAction.translateInput.rawValue: .init(keyCode: 0, modifiers: UInt32(optionKey), key: "A"),
        ShortcutAction.translateSelection.rawValue: .init(keyCode: 2, modifiers: UInt32(optionKey), key: "D"),
        ShortcutAction.translateScreenshot.rawValue: .init(keyCode: 1, modifiers: UInt32(optionKey), key: "S"),
        ShortcutAction.ocrCopy.rawValue: .init(keyCode: 1, modifiers: UInt32(optionKey | shiftKey), key: "S")
    ]

    static func capture(_ event: NSEvent) -> KeyboardShortcut? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.intersection([.command, .option, .control]).isEmpty,
              let characters = event.charactersIgnoringModifiers, !characters.isEmpty else { return nil }
        var modifiers: UInt32 = 0
        for (flag, carbon) in [(NSEvent.ModifierFlags.command, cmdKey), (.option, optionKey), (.control, controlKey), (.shift, shiftKey)] {
            if flags.contains(flag) { modifiers |= UInt32(carbon) }
        }
        let labels: [UInt16: String] = [36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 76: "⌤", 123: "←", 124: "→", 125: "↓", 126: "↑",
                                        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"]
        // Number keys with Shift report symbols ("!" for 1); show the physical key instead.
        let digits: [UInt16: String] = [18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0"]
        return .init(keyCode: UInt32(event.keyCode), modifiers: modifiers, key: labels[event.keyCode] ?? digits[event.keyCode] ?? characters.uppercased())
    }
}

/// Global shortcuts through Carbon: no Accessibility permission needed and the key is not passed to other apps.
@MainActor
final class Hotkeys {
    private var handler: EventHandlerRef?
    private var references: [EventHotKeyRef] = []
    private var registered: [(ShortcutAction, KeyboardShortcut)] = []
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var lastFired: [ShortcutAction: TimeInterval] = [:]
    var onAction: ((ShortcutAction) -> Void)?

    /// Both the Carbon hot key and the event tap may report one key press; act on it once.
    fileprivate func fire(_ action: ShortcutAction) {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastFired[action], now - last < 0.35 { return }
        lastFired[action] = now
        onAction?(action)
    }

    func register(_ shortcuts: [String: KeyboardShortcut], paused: Bool = false) -> [String: String] {
        stop()
        guard !paused else { return [:] }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installation = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard status == noErr else { return status }
            let owner = Unmanaged<Hotkeys>.fromOpaque(context).takeUnretainedValue()
            let id = identifier.id
            // An open menu runs its own tracking loop, where blocks queued for the default mode wait until it
            // closes. Close any menu first, and run in the common modes so the shortcut fires right away.
            MenuTracker.shared.cancel()
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    if let action = ShortcutAction.allCases.first(where: { $0.identifier == id }) { owner.fire(action) }
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installation == noErr else { return Dictionary(uniqueKeysWithValues: shortcuts.keys.map { ($0, "无法安装快捷键事件处理器。") }) }
        var failures: [String: String] = [:]
        for action in ShortcutAction.allCases {
            guard let shortcut = shortcuts[action.rawValue] else { continue }
            var reference: EventHotKeyRef?
            let identifier = EventHotKeyID(signature: 0x53434C50, id: action.identifier)
            let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, identifier, GetApplicationEventTarget(), 0, &reference)
            if status == noErr, let reference { references.append(reference); registered.append((action, shortcut)) }
            else { failures[action.rawValue] = "\(shortcut.display) 已被系统或其他程序占用，请换一个。" }
        }
        startTap()
        return failures
    }

    /// While another app's menu is open, the window server holds back Carbon hot keys. A keyboard event tap
    /// (allowed by the Accessibility permission Sclip already asks for) still sees the keys, so it stands in then.
    private func startTap() {
        guard tap == nil, AXIsProcessTrusted(), !registered.isEmpty else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<Hotkeys>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated { owner.handleTap(type, event) }
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tap = port
        tapSource = source
    }

    private func handleTap(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return Unmanaged.passUnretained(event) }
        let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        var modifiers: UInt32 = 0
        for (flag, carbon) in [(CGEventFlags.maskCommand, cmdKey), (.maskAlternate, optionKey), (.maskControl, controlKey), (.maskShift, shiftKey)] {
            if event.flags.contains(flag) { modifiers |= UInt32(carbon) }
        }
        guard let action = registered.first(where: { $0.1.keyCode == keyCode && $0.1.modifiers == modifiers })?.0,
              Self.menuIsOpen() else { return Unmanaged.passUnretained(event) }
        MenuTracker.shared.cancel()
        // Let the tap return first; the action may take a moment (it freezes the screen, menu included).
        DispatchQueue.main.async { [weak self] in self?.fire(action) }
        return nil
    }

    /// Whether any app shows a menu: a menu bar menu, a status item menu or a context menu.
    private static func menuIsOpen() -> Bool {
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { ($0[kCGWindowLayer as String] as? Int) == menuLevel }
    }

    func stop() {
        references.forEach { UnregisterEventHotKey($0) }
        references.removeAll()
        registered.removeAll()
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil
        tapSource = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}

/// Remembers which of Sclip's menus is open, so a global shortcut can close it before acting.
final class MenuTracker: @unchecked Sendable {
    static let shared = MenuTracker()
    private var open: [NSMenu] = []
    private var observers: [NSObjectProtocol] = []

    func start() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] note in
            if let menu = note.object as? NSMenu { self?.open.append(menu) }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [weak self] note in
            if let menu = note.object as? NSMenu { self?.open.removeAll { $0 === menu } }
        })
    }

    func cancel() {
        let menus = open
        open.removeAll()
        menus.forEach { $0.cancelTrackingWithoutAnimation() }
    }
}
