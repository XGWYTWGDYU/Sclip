import AppKit
import SwiftUI
import Combine

enum ClipFilter: String, CaseIterable, Identifiable {
    case all, favorites, text, link, image, file, captures, translations
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .text: return "文本"
        case .link: return "链接"
        case .image: return "图片"
        case .file: return "文件"
        case .favorites: return "收藏"
        case .captures: return "屏幕截图和录制"
        case .translations: return "翻译"
        }
    }
    /// Each filter is marked by a colored dot.
    var dot: Color {
        switch self {
        case .all: return .gray
        case .text: return .blue
        case .link: return .teal
        case .image: return .green
        case .file: return .pink
        case .favorites: return .red
        case .captures: return .orange
        case .translations: return .purple
        }
    }
}

@MainActor
final class ClipboardPanelModel: ObservableObject {
    @Published var query = "" { didSet { selection = 0 } }
    @Published var filter: ClipFilter = .all { didSet { selection = 0 } }
    @Published var selection = 0
    @Published var position: ClipboardPanelPosition = .bottom
    let store = ClipboardStore.shared
    var onPaste: ((ClipItem, Bool) -> Void)?
    var onClose: (() -> Void)?

    var items: [ClipItem] {
        let base: [ClipItem]
        switch filter {
        case .all: base = store.items.filter { !$0.isArchive }
        case .favorites: base = store.items.filter(\.isFavorite)
        case .text: base = store.items.filter { $0.kind == .text }
        case .link: base = store.items.filter { $0.kind == .link }
        case .image: base = store.items.filter { $0.kind == .image }
        case .file: base = store.items.filter { $0.kind == .file }
        case .captures: base = store.items.filter { $0.kind == .capture }
        case .translations: base = store.items.filter { $0.kind == .translation }
        }
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return base }
        // Images are found by the text recognized in them.
        return base.filter {
            $0.text.localizedCaseInsensitiveContains(query) || $0.displaySource.localizedCaseInsensitiveContains(query)
                || ($0.ocrText ?? "").localizedCaseInsensitiveContains(query)
                || ($0.translations ?? []).contains { $0.text.localizedCaseInsensitiveContains(query) }
        }
    }
    var selected: ClipItem? { let list = items; return list.indices.contains(selection) ? list[selection] : nil }

    func move(_ delta: Int) {
        let count = items.count
        guard count > 0 else { return }
        selection = max(0, min(count - 1, selection + delta))
    }

    func open(_ item: ClipItem) {
        switch item.kind {
        case .link: if let url = item.url { NSWorkspace.shared.open(url) }
        case .file: item.fileURLs.forEach { NSWorkspace.shared.open($0) }
        case .image: NSWorkspace.shared.open(store.mediaURL(item))
        case .capture:
            // Edit in Sclip's own editors; saving writes back to the stored file.
            if item.isRecording { VideoEditorWindowController.open(file: store.mediaURL(item)) }
            else { EditorWindowController.open(file: store.mediaURL(item)) }
        case .translation: TranslationController.shared.translate(item.text)
        case .text:
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if FileManager.default.fileExists(atPath: (trimmed as NSString).expandingTildeInPath) {
                NSWorkspace.shared.open(URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath))
            } else {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("Sclip 文本 \(item.id.uuidString.prefix(6)).txt")
                try? item.text.write(to: url, atomically: true, encoding: .utf8)
                NSWorkspace.shared.open(url)
            }
        }
        onClose?()
    }
    func reveal(_ item: ClipItem) {
        if item.kind == .file { NSWorkspace.shared.activateFileViewerSelecting(item.fileURLs) }
        else if item.kind == .image { NSWorkspace.shared.activateFileViewerSelecting([store.mediaURL(item)]) }
        else if item.kind == .capture { NSWorkspace.shared.activateFileViewerSelecting([store.mediaURL(item)]) }
        onClose?()
    }
    func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Toast.shared.show("已复制")
        onClose?()
    }
    func copy(_ item: ClipItem) {
        store.write(item)
        Toast.shared.show("已复制")
        onClose?()
    }
}

/// Paste-style history panel that docks to a screen edge or follows the mouse. It never activates Sclip,
/// so the app you were typing in stays frontmost and receives the paste.
@MainActor
final class ClipboardPanelController {
    static let shared = ClipboardPanelController()
    private let model = ClipboardPanelModel()
    private var panel: FloatingPanel?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var targetFrame: NSRect = .zero
    /// The app the user was typing in when the panel opened; the paste goes back to it.
    private var pasteTarget: NSRunningApplication?

    init() {
        model.onPaste = { [weak self] item, plain in self?.paste(item, plain: plain) }
        model.onClose = { [weak self] in self?.close() }
    }

    var isVisible: Bool { panel?.isVisible == true }
    var window: NSWindow? { panel }

    func toggle() { isVisible ? close() : show() }

    func show() {
        let preferences = Preferences.shared
        let front = NSWorkspace.shared.frontmostApplication
        pasteTarget = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        model.position = preferences.panelPosition
        model.query = ""
        model.filter = .all
        model.selection = 0
        ClipboardStore.shared.prune()

        let screen = NSScreen.containing(NSEvent.mouseLocation) ?? NSScreen.main!
        let visible = screen.visibleFrame
        let margin: CGFloat = 10
        let frame: NSRect
        let defaults = UserDefaults.standard
        // Sizes the user dragged to are remembered per layout.
        let height = min(visible.height * 0.8, max(Self.minEdgeHeight, defaults.double(forKey: "clipboardPanelHeight").nonZero ?? 306))
        let width = min(visible.width * 0.6, max(Self.minSideWidth, defaults.double(forKey: "clipboardPanelWidth").nonZero ?? 372))
        switch model.position {
        case .bottom: frame = NSRect(x: visible.minX + margin, y: visible.minY + margin, width: visible.width - margin * 2, height: height)
        case .top: frame = NSRect(x: visible.minX + margin, y: visible.maxY - height - margin, width: visible.width - margin * 2, height: height)
        case .left: frame = NSRect(x: visible.minX + margin, y: visible.minY + margin, width: width, height: visible.height - margin * 2)
        case .right: frame = NSRect(x: visible.maxX - width - margin, y: visible.minY + margin, width: width, height: visible.height - margin * 2)
        case .mouse:
            let size = NSSize(width: min(visible.width - 20, max(Self.minMouseSize.width, defaults.double(forKey: "clipboardPanelMouseWidth").nonZero ?? 380)),
                              height: min(visible.height - 20, max(Self.minMouseSize.height, defaults.double(forKey: "clipboardPanelMouseHeight").nonZero ?? 540)))
            let mouse = NSEvent.mouseLocation
            frame = NSRect(x: max(visible.minX + 8, min(mouse.x - 24, visible.maxX - size.width - 8)),
                           y: max(visible.minY + 8, min(mouse.y - size.height + 24, visible.maxY - size.height - 8)),
                           width: size.width, height: size.height)
        }
        targetFrame = frame

        let panel = self.panel ?? FloatingPanel(contentRect: frame, level: .statusBar)
        panel.hasShadow = false
        panel.styleMask.insert(.resizable)
        panel.delegate = resizer
        configureResizing(panel, visible: visible, frame: frame)
        let host = ClearHostingView(rootView: ClipboardPanelView(model: model, store: ClipboardStore.shared))
        // The window size belongs to the user, not to SwiftUI's preferred size.
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.cornerRadius = 25
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        // Wide grab zones along the edges that can move; the window's own resize border is only a few pixels.
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        for edge in resizableEdges {
            let handle = ResizeEdgeView(edge: edge)
            handle.onResize = { [weak self, weak panel] edge, delta in
                guard let self, let panel else { return }
                self.resize(panel, edge: edge, by: delta)
            }
            handle.onEnd = { [weak self] in self?.resizer.onEnd?() }
            handle.place(in: container)
            container.addSubview(handle)
        }
        panel.contentView = container
        panel.setFrame(offscreen(frame), display: false)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.26
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = 1
        }
        self.panel = panel
        installMonitors()
    }

    private static let minEdgeHeight: CGFloat = 200
    private static let minSideWidth: CGFloat = 300
    private static let minMouseSize = NSSize(width: 320, height: 300)
    private let resizer = PanelResizer()

    /// Mouse layout: resize freely. Edge layouts: only the side facing the screen center moves
    /// (height for top/bottom, width for left/right); the panel stays docked to its edge.
    private func configureResizing(_ panel: NSPanel, visible: NSRect, frame: NSRect) {
        switch model.position {
        case .bottom, .top:
            panel.minSize = NSSize(width: frame.width, height: Self.minEdgeHeight)
            panel.maxSize = NSSize(width: frame.width, height: visible.height * 0.8)
        case .left, .right:
            panel.minSize = NSSize(width: Self.minSideWidth, height: frame.height)
            panel.maxSize = NSSize(width: visible.width * 0.6, height: frame.height)
        case .mouse:
            panel.minSize = Self.minMouseSize
            panel.maxSize = visible.size
        }
        let position = model.position
        let margin: CGFloat = 10
        resizer.onEnd = { [weak self, weak panel] in
            guard let self, let panel else { return }
            var docked = panel.frame
            switch position {
            case .bottom: docked.origin.y = visible.minY + margin
            case .top: docked.origin.y = visible.maxY - margin - docked.height
            case .left: docked.origin.x = visible.minX + margin
            case .right: docked.origin.x = visible.maxX - margin - docked.width
            case .mouse: break
            }
            if docked != panel.frame { panel.setFrame(docked, display: true, animate: true) }
            self.targetFrame = docked
            let defaults = UserDefaults.standard
            switch position {
            case .bottom, .top: defaults.set(Double(docked.height), forKey: "clipboardPanelHeight")
            case .left, .right: defaults.set(Double(docked.width), forKey: "clipboardPanelWidth")
            case .mouse:
                defaults.set(Double(docked.width), forKey: "clipboardPanelMouseWidth")
                defaults.set(Double(docked.height), forKey: "clipboardPanelMouseHeight")
            }
        }
    }

    /// Edge layouts resize only on the side facing the screen; the floating layout on every side and corner.
    private var resizableEdges: [ResizeEdgeView.Edge] {
        switch model.position {
        case .bottom: return [.top]
        case .top: return [.bottom]
        case .left: return [.right]
        case .right: return [.left]
        case .mouse: return [.top, .bottom, .left, .right, .topLeft, .topRight, .bottomLeft, .bottomRight]
        }
    }

    private func resize(_ panel: NSPanel, edge: ResizeEdgeView.Edge, by delta: NSPoint) {
        var frame = panel.frame
        let minSize = panel.minSize, maxSize = panel.maxSize
        func clampWidth(_ w: CGFloat) -> CGFloat { min(maxSize.width, max(minSize.width, w)) }
        func clampHeight(_ h: CGFloat) -> CGFloat { min(maxSize.height, max(minSize.height, h)) }
        if edge.movesLeft { let w = clampWidth(frame.width - delta.x); frame.origin.x = frame.maxX - w; frame.size.width = w }
        if edge.movesRight { frame.size.width = clampWidth(frame.width + delta.x) }
        if edge.movesBottom { let h = clampHeight(frame.height - delta.y); frame.origin.y = frame.maxY - h; frame.size.height = h }
        if edge.movesTop { let h = clampHeight(frame.height + delta.y); frame.size.height = h }
        panel.setFrame(frame, display: true)
    }

    private func offscreen(_ frame: NSRect) -> NSRect {
        switch model.position {
        case .bottom: return frame.offsetBy(dx: 0, dy: -40)
        case .top: return frame.offsetBy(dx: 0, dy: 40)
        case .left: return frame.offsetBy(dx: -40, dy: 0)
        case .right: return frame.offsetBy(dx: 40, dy: 0)
        case .mouse: return frame.insetBy(dx: 10, dy: 10)
        }
    }

    /// `immediately` drops the panel at once so it stops being the key window before a paste is posted;
    /// during the fade-out it would still receive the ⌘V.
    func close(immediately: Bool = false) {
        guard let panel, panel.isVisible else { return }
        removeMonitors()
        targetFrame = panel.frame   // the user may have moved or resized it
        if immediately { panel.orderOut(nil); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            panel.animator().setFrame(offscreen(targetFrame), display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.orderOut(nil) })
    }

    /// Selecting an area with the macOS screenshot tool looks like a click elsewhere, but must not hide the panel.
    private func closeUnlessCaptured() {
        if !SystemScreenshot.isActive { close() }
    }

    private func installMonitors() {
        removeMonitors()
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.closeUnlessCaptured() }
        }) { monitors.append(global) }
        // Clicking another app (or another app becoming active) dismisses the panel.
        // The global monitor alone misses some clicks, so losing key status and app switches close it too.
        if let panel {
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // A context menu briefly takes focus; only close if the panel really lost it to something else.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        guard let self, let panel = self.panel, !panel.isKeyWindow, NSApp.windows.allSatisfy({ !($0.className.contains("Menu") && $0.isVisible) }) else { return }
                        self.closeUnlessCaptured()
                    }
                }
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.closeUnlessCaptured() }
        })
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            if let self, let panel = self.panel, event.window !== panel, event.window?.level != .popUpMenu { self.close() }
            return event
        }) { monitors.append(local) }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self, let panel = self.panel, event.window === panel else { return event }
            return self.handle(event) ? nil : event
        }) { monitors.append(keys) }
        if let wheel = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            guard let self, let panel = self.panel, event.window === panel, self.model.position.horizontal else { return event }
            return self.scrollSideways(event) ? nil : event
        }) { monitors.append(wheel) }
    }

    /// In the top/bottom layouts the list scrolls sideways; a vertical wheel or swipe moves it horizontally.
    private func scrollSideways(_ event: NSEvent) -> Bool {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let content = panel?.contentView,
              let scrollView = Self.horizontalScrollView(in: content) else { return false }
        let clip = scrollView.contentView
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 40
        let maxX = max(0, (scrollView.documentView?.frame.width ?? 0) - clip.bounds.width)
        var origin = clip.bounds.origin
        origin.x = min(maxX, max(0, origin.x - delta))
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
        return true
    }

    private static func horizontalScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, let document = scroll.documentView,
           document.frame.width > scroll.contentView.bounds.width + 1 { return scroll }
        for child in view.subviews { if let found = horizontalScrollView(in: child) { return found } }
        return nil
    }
    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        observers.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
    }

    private func handle(_ event: NSEvent) -> Bool {
        // While an input method is composing (e.g. Pinyin), Return/Esc/arrows belong to the IME.
        if let editor = panel?.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let horizontal = model.position.horizontal
        switch event.keyCode {
        case 53: if model.query.isEmpty { close() } else { model.query = "" }; return true
        case 36, 76: if let item = model.selected { paste(item, plain: modifiers.contains(.shift)) }; return true
        case 123 where horizontal: model.move(-1); return true
        case 124 where horizontal: model.move(1); return true
        case 126 where !horizontal: model.move(-1); return true
        case 125 where !horizontal: model.move(1); return true
        case 51 where modifiers == .command: if let item = model.selected { ClipboardStore.shared.delete(item) }; return true
        default: break
        }
        if modifiers == .command, let key = event.charactersIgnoringModifiers {
            if let digit = Int(key), (1...9).contains(digit) {
                let list = model.items
                if list.indices.contains(digit - 1) { paste(list[digit - 1], plain: false) }
                return true
            }
            switch key.lowercased() {
            case "c" where currentEditorSelectionIsEmpty(): if let item = model.selected { model.copy(item) }; return true
            case "d", "p": if let item = model.selected { ClipboardStore.shared.toggleFavorite(item) }; return true
            case "o": if let item = model.selected { model.open(item) }; return true
            default: break
            }
        }
        return false
    }

    private func currentEditorSelectionIsEmpty() -> Bool {
        guard let editor = panel?.firstResponder as? NSTextView else { return true }
        return editor.selectedRange().length == 0
    }

    private func paste(_ item: ClipItem, plain: Bool) {
        ClipboardStore.shared.write(item, plainText: plain)
        guard Preferences.shared.pasteDirectly else { close(); Toast.shared.show("已复制"); return }
        guard AXIsProcessTrusted() else {
            close()
            Toast.shared.show("已复制。允许「辅助功能」权限后可直接粘贴", symbol: "hand.raised.fill", tint: .orange, duration: 3)
            SelectionReader.requestPermission()
            return
        }
        close(immediately: true)
        let text: String? = switch item.kind {
        case .text, .link: item.text
        case .translation: item.bestTranslation ?? item.text
        default: nil
        }
        Paster.paste(into: pasteTarget, fallbackText: text) { outcome in
            switch outcome {
            case .pasted, .insertedViaAccessibility: break
            case .blockedBySecureInput:
                Toast.shared.show("已复制。当前有应用开启了安全输入，请手动 ⌘V", symbol: "lock.fill", tint: .orange, duration: 3)
            case .targetGone: Toast.shared.show("已复制")
            }
        }
    }
}

// MARK: - Views

struct ClipboardPanelView: View {
    @ObservedObject var model: ClipboardPanelModel
    @ObservedObject var store: ClipboardStore
    @FocusState private var searchFocused: Bool

    var body: some View {
        // Lists scroll edge to edge, so cards are cut off by the panel's own edge, not by an inner box.
        VStack(spacing: 10) {
            if model.position == .mouse {
                // The floating panel can be moved by this bar; it still opens at the mouse next time.
                Capsule().fill(Color.primary.opacity(0.22)).frame(width: 38, height: 5)
                    .frame(maxWidth: .infinity).frame(height: 16)
                    .overlay(alignment: .top) {
                        // The grab zone reaches below the bar: the window's top few points are its resize edge.
                        WindowDragArea().frame(width: 140, height: 20)
                    }
                    .zIndex(1)
                    .padding(.bottom, -10)
                    .help("拖动以移动")
            }
            header.padding(.horizontal, 12).padding(.top, model.position == .mouse ? 4 : 12)
            content
        }
        .glassSurface(cornerRadius: 24)
        .padding(1)
        .onAppear { DispatchQueue.main.async { searchFocused = true } }
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                TextField("搜索（含图片中的文字）", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6).frame(height: 28)
            .frame(maxWidth: model.position.horizontal ? 240 : .infinity)

            if model.position.horizontal {
                filters
                Spacer()
                Text("\(model.items.count) 项").font(.system(size: 11)).foregroundStyle(.secondary)
                Menu {
                    switch model.filter {
                    case .captures: Button("删除全部截图和录制", role: .destructive) { store.clearArchive(.capture) }
                    case .translations: Button("删除全部翻译记录", role: .destructive) { store.clearArchive(.translation) }
                    default: Button("清空收藏以外的剪贴板记录") { store.clearUnpinned() }
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
        .overlay(alignment: .bottom) {
            if !model.position.horizontal {
                ScrollView(.horizontal, showsIndicators: false) { filters }
                    .offset(y: 36)
            }
        }
        .padding(.bottom, model.position.horizontal ? 0 : 34)
    }

    private var filters: some View {
        HStack(spacing: 2) {
            ForEach(ClipFilter.allCases) { filter in
                let active = model.filter == filter
                Button { withAnimation(.easeOut(duration: 0.15)) { model.filter = filter } } label: {
                    HStack(spacing: 5) {
                        Circle().fill(filter.dot).frame(width: 7, height: 7)
                        Text(filter.title).font(.system(size: 12, weight: active ? .semibold : .regular))
                    }
                    .padding(.horizontal, 10).frame(height: 24)
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .background { if active { Capsule().fill(Color.primary.opacity(0.1)) } }
                    .contentShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
    }

    private var emptyText: String {
        switch model.filter {
        case .captures: return "关闭截图或录屏的悬浮窗后，它们会保存在这里"
        case .translations: return "翻译过的内容会保存在这里"
        case .favorites: return "还没有收藏"
        default: return "复制的内容会出现在这里"
        }
    }

    @ViewBuilder private var content: some View {
        let items = model.items
        if items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "list.clipboard").font(.system(size: 30, weight: .light)).foregroundStyle(.tertiary)
                Text(!model.query.isEmpty ? "没有匹配的记录" : emptyText).font(.system(size: 13)).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.position.horizontal {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            ClipCard(item: item, index: index, selected: index == model.selection, model: model, compact: false)
                                .frame(width: 216)
                                .id(item.id)
                        }
                    }.padding(.horizontal, 14).padding(.top, 4).padding(.bottom, 14)
                }
                .onChange(of: model.selection) { _, value in
                    if items.indices.contains(value) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(items[value].id, anchor: .center) } }
                }
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            ClipCard(item: item, index: index, selected: index == model.selection, model: model, compact: true)
                                .id(item.id)
                        }
                    }.padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 12)
                }
                .onChange(of: model.selection) { _, value in
                    if items.indices.contains(value) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(items[value].id, anchor: .center) } }
                }
            }
        }
    }
}

/// Card in the style of a native clipboard manager: source app and age on top, the content in the middle,
/// facts about it (length, size, shortcut) at the bottom.
private struct ClipCard: View {
    let item: ClipItem
    let index: Int
    let selected: Bool
    @ObservedObject var model: ClipboardPanelModel
    let compact: Bool
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            preview
                .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity, alignment: .topLeading)
                .frame(height: compact ? previewHeight : nil)
            footer
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .textBackgroundColor).opacity(0.78)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(hovering ? 0.16 : 0.07)), lineWidth: selected ? 2 : 1))
        .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { model.onPaste?(item, false) }
        .onTapGesture { model.selection = index }
        .onDrag { model.store.itemProvider(for: item) }
        .contextMenu {
            Button("粘贴") { model.onPaste?(item, false) }
            if item.kind == .text || item.kind == .link { Button("以纯文本粘贴") { model.onPaste?(item, true) } }
            Button("复制") { model.copy(item) }
            if item.kind == .image || (item.kind == .capture && !item.isRecording) { Button("拷贝图片中的文本") { model.store.copyImageText(item) } }
            if item.kind == .translation {
                Button("复制原文") { model.copyText(item.text) }
                ForEach(item.translations ?? [], id: \.provider) { result in
                    Button("复制 \(result.provider) 译文") { model.copyText(result.text) }
                }
            }
            Button(openTitle) { model.open(item) }
            if item.kind == .file || item.kind == .image || item.kind == .capture { Button("在访达中显示") { model.reveal(item) } }
            Divider()
            Button(item.isFavorite ? "取消收藏" : "添加到收藏") { model.store.toggleFavorite(item) }
            Button("删除", role: .destructive) { model.store.delete(item) }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            AppIcon(bundleID: item.sourceBundleID).frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.displaySource).font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                Text(item.date, format: .relative(presentation: .named)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if hovering || item.isFavorite {
                Button { model.store.toggleFavorite(item) } label: {
                    Image(systemName: item.isFavorite ? "star.fill" : "star")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(item.isFavorite ? Color.yellow : Color.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.isFavorite ? "取消收藏 ⌘D" : "添加到收藏 ⌘D")
            } else {
                Image(systemName: kindSymbol).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 18, height: 18)
            }
        }
        .padding(.horizontal, 10).frame(height: 40)
        .background(Color.primary.opacity(0.045))
    }

    private var footer: some View {
        HStack(spacing: 5) {
            if let symbol = footerSymbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
            Text(footerText).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if index < 9 { Text("⌘\(index + 1)").font(.system(size: 9.5, weight: .medium, design: .rounded)).foregroundStyle(.tertiary) }
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10).frame(height: 26)
    }

    private var previewHeight: CGFloat {
        switch item.kind {
        case .image, .capture: return 110
        case .translation: return 84
        case .file: return 52
        case .link: return 46
        case .text: return min(84, max(28, CGFloat(min(4, item.text.split(separator: "\n", omittingEmptySubsequences: false).count)) * 17 + 12))
        }
    }

    private var openTitle: String {
        switch item.kind {
        case .link: return "在浏览器中打开"
        case .image: return "用预览打开"
        case .file: return "打开"
        case .text: return "用文本编辑打开"
        case .capture: return item.isRecording ? "在视频编辑器中打开" : "在编辑器中打开"
        case .translation: return "重新翻译"
        }
    }

    /// Text that reads like source code is shown in a monospaced font.
    private var looksLikeCode: Bool {
        guard item.kind == .text, item.text.contains("\n") else { return false }
        let sample = item.text.prefix(2000)
        let symbols = sample.filter { "{}();=<>[]/\\".contains($0) }.count
        return Double(symbols) / Double(max(1, sample.count)) > 0.04
    }

    private var kindSymbol: String {
        switch item.kind {
        case .text: return looksLikeCode ? "chevron.left.forwardslash.chevron.right" : "doc.plaintext"
        case .link: return "link"
        case .image: return "photo"
        case .file: return "doc"
        case .capture: return item.isRecording ? "video" : "camera.viewfinder"
        case .translation: return "translate"
        }
    }

    private var footerSymbol: String? {
        switch item.kind {
        case .text: return looksLikeCode ? "chevron.left.forwardslash.chevron.right" : nil
        case .image, .capture: return (item.ocrText?.isEmpty == false) ? "text.viewfinder" : nil
        default: return nil
        }
    }

    private var footerText: String {
        switch item.kind {
        case .text: return "\(item.text.count) 个字符"
        case .link: return item.url?.host ?? item.text
        case .image:
            var parts = ["\(item.imageWidth) × \(item.imageHeight)"]
            if let bytes = model.store.imageByteCount(item) { parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) }
            return parts.joined(separator: "  ")
        case .capture:
            var parts = ["\(item.imageWidth) × \(item.imageHeight)"]
            if item.isRecording, let duration = item.duration { parts.append(String(format: "%d:%02d", Int(duration) / 60, Int(duration) % 60)) }
            if let bytes = (try? FileManager.default.attributesOfItem(atPath: model.store.mediaURL(item).path)[.size]) as? Int {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
            }
            return parts.joined(separator: "  ")
        case .translation:
            return item.languages ?? "翻译"
        case .file:
            return item.files.count == 1 ? ((item.files[0] as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath : "\(item.files.count) 个文件"
        }
    }

    @ViewBuilder private var preview: some View {
        switch item.kind {
        case .text:
            Text(item.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(looksLikeCode ? .system(size: 11, design: .monospaced) : .system(size: 12.5))
                .lineLimit(compact ? 4 : 9)
                .foregroundStyle(.primary.opacity(0.9))
                .padding(.horizontal, 10).padding(.top, 9)
        case .link:
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url?.host ?? "").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(item.text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(compact ? 1 : 5).truncationMode(.middle)
            }
            .padding(.horizontal, 10).padding(.top, 9)
        case .image:
            if let image = model.store.thumbnail(for: item) {
                // The picture fills the card body edge to edge.
                Color.clear
                    .overlay(Image(nsImage: image).resizable().aspectRatio(contentMode: .fill))
                    .clipped()
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .capture:
            ZStack {
                if let image = model.store.thumbnail(for: item) {
                    Color.clear
                        .overlay(Image(nsImage: image).resizable().aspectRatio(contentMode: .fill))
                        .clipped()
                } else {
                    Image(systemName: "photo").foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if item.isRecording {
                    Image(systemName: "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(.black.opacity(0.5)))
                }
            }
        case .translation:
            VStack(alignment: .leading, spacing: 5) {
                Text(item.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(compact ? 1 : 3)
                Text(item.bestTranslation ?? "")
                    .font(.system(size: 12.5)).foregroundStyle(.primary.opacity(0.9)).lineLimit(compact ? 3 : 6)
            }
            .padding(.horizontal, 10).padding(.top, 9)
        case .file:
            VStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: item.files.first ?? "/")).resizable().frame(width: compact ? 34 : 64, height: compact ? 34 : 64)
                Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }
}

private struct AppIcon: View {
    let bundleID: String?
    var body: some View {
        if bundleID == ClipItem.universalClipboard || bundleID == "com.apple.loginwindow" {
            Image(systemName: "laptopcomputer.and.iphone").resizable().scaledToFit().foregroundStyle(.secondary).padding(1)
        } else if let bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
        } else {
            Image(systemName: "doc.on.clipboard").resizable().scaledToFit().foregroundStyle(.secondary)
        }
    }
}


/// Reports the end of a live resize so the clipboard panel can re-dock and remember its size.
private final class PanelResizer: NSObject, NSWindowDelegate {
    var onEnd: (() -> Void)?
    func windowDidEndLiveResize(_ notification: Notification) {
        MainActor.assumeIsolated { onEnd?() }
    }
}

private extension Double {
    var nonZero: Double? { self > 0 ? self : nil }
}


/// An invisible strip along a panel edge that shows the resize cursor and resizes the window when dragged.
final class ResizeEdgeView: NSView {
    enum Edge {
        case top, bottom, left, right, topLeft, topRight, bottomLeft, bottomRight
        var movesTop: Bool { self == .top || self == .topLeft || self == .topRight }
        var movesBottom: Bool { self == .bottom || self == .bottomLeft || self == .bottomRight }
        var movesLeft: Bool { self == .left || self == .topLeft || self == .bottomLeft }
        var movesRight: Bool { self == .right || self == .topRight || self == .bottomRight }
    }
    let edge: Edge
    var onResize: ((Edge, NSPoint) -> Void)?
    var onEnd: (() -> Void)?
    private var last: NSPoint?
    private let thickness: CGFloat = 10

    init(edge: Edge) {
        self.edge = edge
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    func place(in container: NSView) {
        let b = container.bounds, t = thickness, corner: CGFloat = 18
        switch edge {
        case .top: frame = NSRect(x: corner, y: b.maxY - t, width: b.width - corner * 2, height: t); autoresizingMask = [.width, .minYMargin]
        case .bottom: frame = NSRect(x: corner, y: 0, width: b.width - corner * 2, height: t); autoresizingMask = [.width, .maxYMargin]
        case .left: frame = NSRect(x: 0, y: corner, width: t, height: b.height - corner * 2); autoresizingMask = [.height, .maxXMargin]
        case .right: frame = NSRect(x: b.maxX - t, y: corner, width: t, height: b.height - corner * 2); autoresizingMask = [.height, .minXMargin]
        case .topLeft: frame = NSRect(x: 0, y: b.maxY - corner, width: corner, height: corner); autoresizingMask = [.maxXMargin, .minYMargin]
        case .topRight: frame = NSRect(x: b.maxX - corner, y: b.maxY - corner, width: corner, height: corner); autoresizingMask = [.minXMargin, .minYMargin]
        case .bottomLeft: frame = NSRect(x: 0, y: 0, width: corner, height: corner); autoresizingMask = [.maxXMargin, .maxYMargin]
        case .bottomRight: frame = NSRect(x: b.maxX - corner, y: 0, width: corner, height: corner); autoresizingMask = [.minXMargin, .maxYMargin]
        }
    }

    private var cursor: NSCursor {
        switch edge {
        case .top, .bottom: return .resizeUpDown
        case .left, .right: return .resizeLeftRight
        case .topLeft, .bottomRight: return NSCursor.frameResize(position: .topLeft, directions: .all)
        case .topRight, .bottomLeft: return NSCursor.frameResize(position: .topRight, directions: .all)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // .activeAlways: the panel never activates Sclip, so cursor rects alone would not apply.
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .cursorUpdate, .mouseMoved], owner: self))
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
    override func cursorUpdate(with event: NSEvent) { cursor.set() }
    override func mouseEntered(with event: NSEvent) { cursor.set() }
    override func mouseMoved(with event: NSEvent) { cursor.set() }
    override func mouseExited(with event: NSEvent) { if last == nil { NSCursor.arrow.set() } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) { last = NSEvent.mouseLocation; cursor.set() }
    override func mouseDragged(with event: NSEvent) {
        guard let start = last else { return }
        let now = NSEvent.mouseLocation
        last = now
        cursor.set()
        onResize?(edge, NSPoint(x: now.x - start.x, y: now.y - start.y))
    }
    override func mouseUp(with event: NSEvent) {
        last = nil
        onEnd?()
    }
}
