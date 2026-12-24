#if !arch(arm64)
#error("Sclip supports Apple Silicon (arm64) only.")
#endif
import AppKit
import UniformTypeIdentifiers
import Combine

@main
enum SclipMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let preferences = Preferences.shared
    private let hotkeys = Hotkeys()
    private var statusItem: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        do { try AppPaths.current.prepare() } catch { Toast.shared.error("无法创建数据目录：\(error.localizedDescription)") }
        cleanStaleCaptures()
        ShelfDropReceiver.cleanStaleFiles()
        ClipboardStore.shared.load()
        ClipboardMonitor.shared.start()
        NotchShelfController.shared.start()
        FnHoldTrigger.shared.onTrigger = { CircleSearchController.shared.start() }
        FnHoldTrigger.shared.start()
        TranslationController.shared.start()
        TextRecognizer.warmUp()
        TranslationController.shared.onSettings = { SettingsWindowController.shared.show(.translation) }
        _ = CaptureCoordinator.shared

        MenuTracker.shared.start()
        hotkeys.onAction = { [weak self] action in self?.perform(action) }
        Publishers.CombineLatest(preferences.$shortcuts, preferences.$isRecordingShortcut)
            .receive(on: RunLoop.main)
            .sink { [weak self] shortcuts, recording in
                guard let self else { return }
                self.preferences.shortcutFailures = self.hotkeys.register(shortcuts, paused: recording)
                self.buildStatusItem()
            }
            .store(in: &cancellables)
        preferences.$hideMenuBarIcon.receive(on: RunLoop.main).sink { [weak self] hidden in self?.statusItem?.isVisible = !hidden }.store(in: &cancellables)
        Publishers.MergeMany(preferences.$historyDays, preferences.$historyLimit, preferences.$translationLimit,
                             preferences.$captureLimit, preferences.$captureSizeLimitMB)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { _ in ClipboardStore.shared.prune() }.store(in: &cancellables)
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in MainActor.assumeIsolated { ClipboardStore.shared.prune() } }
        buildMainMenu()

        if !CGPreflightScreenCaptureAccess() || !preferences.shortcutFailures.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { SettingsWindowController.shared.show(.general) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeys.stop()
        NotchShelfController.shared.stop()
        FnHoldTrigger.shared.stop()
        TranslationController.shared.stop()
        if ScreenRecorder.shared.isRecording { ScreenRecorder.shared.stop() }
    }

    /// Clicking the Dock icon brings back the open editors (or settings); only with nothing open does it show settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let documents = NSApp.windows.filter { ($0.isVisible || $0.isMiniaturized) && !($0 is NSPanel) && $0.level == .normal }
        if documents.isEmpty {
            SettingsWindowController.shared.show()
        } else {
            documents.forEach { $0.isMiniaturized ? $0.deminiaturize(nil) : $0.orderFront(nil) }
            documents.first?.makeKey()
        }
        return false
    }

    /// sclip://<action>, e.g. sclip://captureHub or sclip://clipboardHistory — for Shortcuts, Raycast and scripts.
    func application(_ application: NSApplication, open urls: [URL]) {
        // Images and videos opened with Sclip go straight into the matching editor.
        for url in urls where url.isFileURL {
            let type = UTType(filenameExtension: url.pathExtension)
            if type?.conforms(to: .movie) == true { VideoEditorWindowController.open(file: url) }
            else if type?.conforms(to: .image) == true { EditorWindowController.open(file: url) }
        }
        for url in urls where url.scheme == "sclip" {
            let name = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if name == "settings" { SettingsWindowController.shared.show(); continue }
            if let action = ShortcutAction.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) { perform(action) }
        }
    }

    func perform(_ action: ShortcutAction) {
        switch action {
        case .captureArea: CaptureCoordinator.shared.captureArea()
        case .captureHub: CaptureCoordinator.shared.showHub()
        case .captureWindow: CaptureCoordinator.shared.pickWindow()
        case .captureFrontWindow: CaptureCoordinator.shared.captureFrontWindow()
        case .scrollCapture: ScrollCaptureController.shared.start()
        case .recordScreen: CaptureCoordinator.shared.showHub(mode: .record)
        case .clipboardHistory: ClipboardPanelController.shared.toggle()
        case .openShelf: NotchShelfController.shared.toggle()
        case .translateInput: TranslationController.shared.openInput()
        case .translateSelection: TranslationController.shared.translateSelection()
        case .translateScreenshot: TranslationController.shared.screenshotTranslate()
        case .ocrCopy: TranslationController.shared.screenshotTranslate(copyOnly: true)
        case .circleSearch: CircleSearchController.shared.start()
        }
    }

    /// Temporary capture files from a previous session (cards are gone once the app quits).
    private func cleanStaleCaptures() {
        let folder = AppPaths.current.captures
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Menus

    private func buildStatusItem() {
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "Sclip")
        let menu = NSMenu()
        for group in ShortcutGroup.allCases {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for action in ShortcutAction.allCases where action.group == group {
                let entry = NSMenuItem(title: action.title, action: #selector(menuAction(_:)), keyEquivalent: "")
                entry.target = self
                entry.representedObject = action.rawValue
                entry.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
                // Native key equivalents: macOS aligns the shortcut column like any other menu.
                if let shortcut = preferences.shortcut(action), let key = shortcut.menuKeyEquivalent {
                    entry.keyEquivalent = key
                    entry.keyEquivalentModifierMask = shortcut.menuModifiers
                }
                menu.addItem(entry)
            }
        }
        if !preferences.shortcutFailures.isEmpty {
            menu.addItem(.separator())
            let warning = NSMenuItem(title: "部分快捷键冲突，前往设置…", action: #selector(showSettings), keyEquivalent: "")
            warning.target = self
            warning.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            menu.addItem(warning)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "退出 Sclip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        item.isVisible = !preferences.hideMenuBarIcon
        statusItem = item
    }

    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Sclip", action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Sclip", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 Sclip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        for (title, selector, key) in [("撤销", Selector(("undo:")), "z"), ("重做", Selector(("redo:")), "Z"), ("剪切", #selector(NSText.cut(_:)), "x"),
                                       ("复制", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(NSMenuItem(title: title, action: selector, keyEquivalent: key))
        }
        editItem.submenu = edit
        main.addItem(editItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = ShortcutAction(rawValue: raw) else { return }
        // Let the menu close before overlays appear.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.perform(action) }
    }
    @objc private func showSettings() { SettingsWindowController.shared.show() }
    @objc private func showAbout() { SettingsWindowController.shared.show(.about) }
}
