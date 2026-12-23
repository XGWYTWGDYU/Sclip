import AppKit
import SwiftUI

/// The settings window as the HIG describes it for Mac apps: a toolbar of panes, the window titled after the
/// selected pane, a fixed width, and each pane sized to its content.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    static let shared = SettingsWindowController()

    enum Tab: String, CaseIterable, Identifiable {
        case general, capture, translation, clipboard, shelf, shortcuts, about
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return "通用"
            case .capture: return "截图与录屏"
            case .translation: return "翻译"
            case .clipboard: return "剪贴板"
            case .shelf: return "中转站"
            case .shortcuts: return "快捷键"
            case .about: return "关于"
            }
        }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .capture: return "camera.viewfinder"
            case .translation: return "character.bubble"
            case .clipboard: return "list.clipboard"
            case .shelf: return "tray.and.arrow.down"
            case .shortcuts: return "command"
            case .about: return "info.circle"
            }
        }
        /// Pane heights: long panes scroll inside; short ones fit without empty space.
        var height: CGFloat {
            switch self {
            case .general: return 430
            case .capture: return 550
            case .translation, .clipboard: return 600
            case .shelf: return 420
            case .shortcuts: return 600
            case .about: return 360
            }
        }
    }

    static let width: CGFloat = 620
    private var panes: [Tab: NSViewController] = [:]
    private var current: Tab = .general

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Tab.general.height),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let toolbar = NSToolbar(identifier: "SclipSettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .preference
        select(.general, animate: false)
        window.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func pane(_ tab: Tab) -> NSViewController {
        if let pane = panes[tab] { return pane }
        let preferences = Preferences.shared
        let root: AnyView
        switch tab {
        case .general: root = AnyView(GeneralSettingsView(preferences: preferences))
        case .capture: root = AnyView(CaptureSettingsView(preferences: preferences))
        case .translation: root = AnyView(TranslationSettingsView(preferences: preferences))
        case .clipboard: root = AnyView(ClipboardSettingsView(preferences: preferences, rules: .shared))
        case .shelf: root = AnyView(ShelfSettingsView(preferences: preferences))
        case .shortcuts: root = AnyView(ShortcutSettingsView(preferences: preferences))
        case .about: root = AnyView(AboutView())
        }
        let controller = NSHostingController(rootView: root.frame(maxWidth: .infinity, maxHeight: .infinity))
        // The window decides the size; SwiftUI just fills it.
        controller.sizingOptions = []
        panes[tab] = controller
        return controller
    }

    /// Shows one pane: the window is titled after it and resizes to its height, keeping its top edge in place.
    private func select(_ tab: Tab, animate: Bool) {
        guard let window else { return }
        current = tab
        window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(tab.rawValue)
        window.title = tab.title
        let controller = pane(tab)
        let content = NSRect(x: 0, y: 0, width: Self.width, height: tab.height)
        var frame = window.frameRect(forContentRect: content)
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        // Swap the view first (one pane at a time), then let the window grow or shrink to it.
        window.contentViewController = nil
        let view = controller.view
        view.frame = NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
        window.contentView = view
        window.setFrame(frame, display: true, animate: animate && window.isVisible)
    }

    @objc private func toolbarSelect(_ sender: NSToolbarItem) {
        guard let tab = Tab(rawValue: sender.itemIdentifier.rawValue), tab != current else { return }
        select(tab, animate: true)
    }

    func show(_ tab: Tab? = nil) {
        if let tab, tab != current { select(tab, animate: window?.isVisible == true) }
        DockPresence.show(self)
        AppActivation.bringForward(window)
    }

    func windowWillClose(_ notification: Notification) {
        // Back to a menu-bar-only app once settings are closed.
        DockPresence.hide(self)
    }
}

extension SettingsWindowController: NSToolbarDelegate {
    private var identifiers: [NSToolbarItem.Identifier] { Tab.allCases.map { NSToolbarItem.Identifier($0.rawValue) } }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = Tab(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.title
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(toolbarSelect(_:))
        return item
    }
}

// MARK: - Shared pieces

struct SettingsCaption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

/// All global shortcuts in one pane, grouped by feature.
struct ShortcutSettingsView: View {
    @ObservedObject var preferences: Preferences
    var body: some View {
        Form {
            group(.capture, "截图与录屏")
            group(.translation, "翻译")
            group(.clipboard, "剪贴板")
            group(.shelf, "中转站")
        }
        .formStyle(.grouped)
    }
    private func group(_ group: ShortcutGroup, _ title: String) -> some View {
        Section {
            ForEach(ShortcutAction.allCases.filter { $0.group == group }) { ShortcutSettingsRow(action: $0, preferences: preferences) }
        } header: {
            HStack {
                Text(title)
                Spacer()
                Button("恢复默认") { preferences.restoreShortcuts(group) }
                    .buttonStyle(.link).font(.callout)
            }
        } footer: {
            if group == .shelf { SettingsCaption("点击快捷键后按下新的组合键。Esc 取消，删除键停用。") }
        }
    }
}

struct FolderPicker: View {
    let title: String
    @Binding var path: String
    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: (path as NSString).expandingTildeInPath)).resizable().frame(width: 16, height: 16)
                Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Button("更改…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    panel.directoryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                    if panel.runModal() == .OK, let url = panel.url { path = url.path }
                }
            }
        }
    }
}
