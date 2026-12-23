import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Combine

@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    private static var open: [EditorWindowController] = []
    private let model: EditorModel
    private let item: CaptureItem
    /// An image file opened with Sclip: saved in place or elsewhere, never returned to a card.
    private let fileURL: URL?
    private var savedRevision = 0
    private var onFinish: ((CGImage?) -> Void)?
    var onDiscard: (() -> Void)?
    private let toolControl = NSSegmentedControl()
    private let colorButton = NSButton()
    private var palettePanel: FloatingPanel?
    private var paletteAnchorView: NSView?
    private var paletteIsPicker = false
    private var sampling = false
    private var paletteMonitors: [Any] = []
    private let pickerState = ColorPickerState()
    private var observations: Set<AnyCancellable> = []
    private var strokeMenus: [EditorTool: NSMenu] = [:]

    /// Opens the editor; `finish` receives the edited image on Done, or nil when the editor is closed.
    static func edit(_ item: CaptureItem, onDiscard: (() -> Void)? = nil, finish: @escaping (CGImage?) -> Void) {
        if let existing = open.first(where: { $0.item === item }) { existing.window?.makeKeyAndOrderFront(nil); return }
        let controller = EditorWindowController(item: item, finish: finish)
        controller.onDiscard = onDiscard
        open.append(controller)
        DockPresence.show(controller)
        AppActivation.bringForward(controller.window)
    }

    /// Opens an image file from Finder ("Open With Sclip").
    static func open(file url: URL) {
        if let existing = open.first(where: { $0.fileURL == url }) { existing.window?.makeKeyAndOrderFront(nil); return }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            Toast.shared.error("无法打开「\(url.lastPathComponent)」。"); return
        }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0, height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        // Full size, with the photo's orientation applied.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, height, 1)]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            Toast.shared.error("无法打开「\(url.lastPathComponent)」。"); return
        }
        // Large photos get proportionally thicker lines and bigger text.
        let scale = max(1, (CGFloat(max(image.width, image.height)) / 1600).rounded())
        let controller = EditorWindowController(item: CaptureItem(image: image, scale: scale), fileURL: url, finish: nil)
        open.append(controller)
        DockPresence.show(controller)
        AppActivation.bringForward(controller.window)
    }

    private init(item: CaptureItem, fileURL: URL? = nil, finish: ((CGImage?) -> Void)?) {
        self.item = item
        self.fileURL = fileURL
        self.onFinish = finish
        model = EditorModel(image: item.image, scale: item.scale)
        let screen = NSScreen.containing(NSEvent.mouseLocation) ?? NSScreen.main!
        let image = item.pointSize
        let width = min(screen.visibleFrame.width * 0.86, max(980, image.width + 96))
        let height = min(screen.visibleFrame.height * 0.86, max(560, image.height + 150))
        let window = EditorNSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 900, height: 480)
        window.isReleasedWhenClosed = false
        window.title = fileURL?.lastPathComponent ?? "编辑截图"
        window.representedURL = fileURL
        window.center()
        super.init(window: window)
        window.delegate = self
        window.model = model
        window.contentView = NSHostingView(rootView: EditorView(model: model))
        let toolbar = NSToolbar(identifier: "SclipEditor")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        observeModel()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func flattened() -> CGImage? {
        if model.tool == .crop { model.tool = .select }
        return model.render()
    }


    @objc private func copyImage() {
        guard let image = flattened(), let png = image.pngData() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(png, forType: .png)
        Toast.shared.show("已复制编辑后的图片")
        guard fileURL == nil else { return }
        // Copying a capture finishes the job: close the editor and its card.
        let discard = onDiscard
        onDiscard = nil
        onFinish = nil
        window?.close()
        discard?()
    }

    @objc private func deleteCapture() {
        guard fileURL == nil else { return }
        // Close the editor without returning to the floating card; discarding archives the capture into the clipboard screenshot panel.
        let discard = onDiscard
        onDiscard = nil
        onFinish = nil
        window?.close()
        discard?()
    }

    @objc func saveAs() {
        guard let window, let image = flattened() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.nameFieldStringValue = fileURL.map { $0.deletingPathExtension().lastPathComponent + " 编辑.png" } ?? item.fileName
        panel.directoryURL = fileURL?.deletingLastPathComponent() ?? Preferences.shared.saveFolder
        panel.canCreateDirectories = true
        let format = NSPopUpButton(frame: .zero, pullsDown: false)
        format.addItems(withTitles: ["PNG", "JPEG"])
        format.target = FormatSwitcher.shared
        format.action = #selector(FormatSwitcher.changed(_:))
        FormatSwitcher.shared.panel = panel
        let accessory = NSStackView(views: [NSTextField(labelWithString: "格式："), format])
        accessory.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        panel.accessoryView = accessory
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else { self.closingAfterSave = false; return }
            let jpeg = url.pathExtension.lowercased() == "jpg" || url.pathExtension.lowercased() == "jpeg"
            let data = jpeg ? image.jpegData() : image.pngData()
            do {
                try data?.write(to: url, options: .atomic)
                self.savedRevision = self.model.revision
                Toast.shared.show("已保存「\(url.lastPathComponent)」")
                if self.closingAfterSave { window.close() }
            } catch { self.closingAfterSave = false; Toast.shared.error(error.localizedDescription) }
        }
    }

    // MARK: Files

    private var closingAfterSave = false
    private var isDirty: Bool { model.revision != savedRevision || (model.tool == .crop && model.pendingCrop != model.crop) }

    /// Overwrite the original file or save a copy.
    @objc func save() {
        guard let window, let fileURL else { saveAs(); return }
        let alert = NSAlert()
        alert.messageText = "保存「\(fileURL.lastPathComponent)」"
        alert.informativeText = "可以覆盖原文件，或另存为新文件。"
        alert.addButton(withTitle: "覆盖原文件")
        alert.addButton(withTitle: "另存为…")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn: self.overwrite(fileURL)
            case .alertSecondButtonReturn: DispatchQueue.main.async { self.saveAs() }
            default: self.closingAfterSave = false
            }
        }
    }

    /// Writes in the file's own format when Image I/O can produce it.
    private func overwrite(_ url: URL) {
        guard let image = flattened() else { return }
        let type = UTType(filenameExtension: url.pathExtension) ?? .png
        let writable = (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(type.identifier)
        guard writable, let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            Toast.shared.error("无法写入这种格式，请使用「另存为」。")
            closingAfterSave = false
            return
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            Toast.shared.error("保存失败。")
            closingAfterSave = false
            return
        }
        savedRevision = model.revision
        Toast.shared.show("已保存「\(url.lastPathComponent)」")
        if closingAfterSave { window?.close() }
    }

    /// Files with unsaved edits ask before closing; captures just go back to their card.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let fileURL, isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = "要保存对「\(fileURL.lastPathComponent)」的更改吗？"
        alert.informativeText = "如果不保存，你的更改将会丢失。"
        alert.addButton(withTitle: "保存…")
        alert.addButton(withTitle: "不保存")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.closingAfterSave = true
                DispatchQueue.main.async { self.save() }
            case .alertSecondButtonReturn:
                sender.close()
            default: break
            }
        }
        return false
    }

    /// Closing the window is "Done": the edited image goes back to its thumbnail card.
    func windowWillClose(_ notification: Notification) {
        closePalette()
        let image = onFinish != nil && fileURL == nil && (model.canUndo || model.tool == .crop) ? flattened() : nil
        let callback = onFinish
        onFinish = nil
        callback?(image)
        Self.open.removeAll { $0 === self }
        DockPresence.hide(self)
    }
}

private final class FormatSwitcher: NSObject {
    static let shared = FormatSwitcher()
    weak var panel: NSSavePanel?
    @objc func changed(_ sender: NSPopUpButton) {
        guard let panel else { return }
        let jpeg = sender.indexOfSelectedItem == 1
        panel.allowedContentTypes = jpeg ? [.jpeg] : [.png]
        let base = (panel.nameFieldStringValue as NSString).deletingPathExtension
        panel.nameFieldStringValue = base + (jpeg ? ".jpg" : ".png")
    }
}

/// Routes ⌘Z / ⇧⌘Z / ⌘C even though Sclip is an accessory app with a minimal menu.
private final class EditorNSWindow: NSWindow {
    weak var model: EditorModel?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if !(firstResponder is NSTextView) {
            if modifiers == .command && key == "z" { model?.undo(); return true }
            if modifiers == [.command, .shift] && key == "z" { model?.redo(); return true }
        }
        if modifiers == .command && key == "w" { performClose(nil); return true }
        if modifiers == .command && key == "s" { (windowController as? EditorWindowController)?.save(); return true }
        if modifiers == .command && (key == "\r" || event.keyCode == 36) { performClose(nil); return true }
        if let canvas = contentView?.firstDescendant(EditorCanvas.self) {
            if modifiers.subtracting(.shift) == .command && (key == "=" || key == "+") { canvas.zoomIn(); return true }
            if modifiers == .command && key == "-" { canvas.zoomOut(); return true }
            if modifiers == .command && key == "0" { canvas.zoomToFit(); return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Native toolbar

private extension NSToolbarItem.Identifier {
    static let tools = Self("tools"), colors = Self("colors")
    static let copy = Self("copy"), delete = Self("delete"), save = Self("save")
}

extension EditorWindowController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.tools, .space, .colors, .flexibleSpace, .copy] + (fileURL != nil ? [.space, .save] : [.delete])
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case .tools:
            configure(toolControl, images: EditorTool.allCases.map { symbol($0.symbol, $0.title) }, tips: EditorTool.allCases.map(\.title), action: #selector(toolChanged))
            attachStrokeMenus()
            item.view = toolControl
            item.label = "工具"
            item.visibilityPriority = .high
        case .colors:
            // One button showing the current color; its panel lists the palette and the color picker.
            colorButton.bezelStyle = .toolbar
            colorButton.imagePosition = .imageOnly
            colorButton.target = self
            colorButton.action = #selector(showColorMenu)
            colorButton.toolTip = "颜色"
            pickerState.onChange = { [weak self] color in self?.model.pickCustomColor(color) }
            pickerState.onSample = { [weak self] in self?.sampleScreenColor() }
            refreshColorButton()
            item.view = colorButton
            item.label = "颜色"
            item.visibilityPriority = .high
        case .save:
            let button = NSButton(title: "保存…", target: self, action: #selector(save))
            button.bezelStyle = .push
            item.view = button
            item.label = "保存"
        case .copy:
            item.image = symbol("doc.on.doc", "复制")
            item.label = "复制"
            item.toolTip = "复制编辑后的图片"
            item.isBordered = true
            item.target = self
            item.action = #selector(copyImage)
        case .delete:
            item.image = symbol("trash", "删除")
            item.label = "删除"
            item.toolTip = "关闭编辑窗口并不再显示浮窗"
            item.isBordered = true
            item.target = self
            item.action = #selector(deleteCapture)
        default:
            return nil
        }
        return item
    }

    private func configure(_ control: NSSegmentedControl, images: [NSImage], tips: [String], action: Selector) {
        control.segmentCount = images.count
        control.trackingMode = .selectOne
        control.segmentStyle = .automatic
        for (index, image) in images.enumerated() {
            control.setImage(image, forSegment: index)
            control.setToolTip(tips[index], forSegment: index)
            control.setWidth(28, forSegment: index)
        }
        control.target = self
        control.action = action
    }

    private func symbol(_ name: String, _ label: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()
    }

    private static func strokeImage(_ width: CGFloat) -> NSImage { strokeImage(width, color: nil) }
    private static func strokeImage(_ width: CGFloat, color: NSColor?) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 14), flipped: false) { rect in
            let line = NSBezierPath(roundedRect: NSRect(x: 1, y: rect.midY - width / 2, width: rect.width - 2, height: width), xRadius: width / 2, yRadius: width / 2)
            (color ?? .black).setFill()
            line.fill()
            return true
        }
        image.isTemplate = color == nil
        return image
    }

    /// Selected segments draw their icon in the system accent color (the glass toolbar ignores bezel tints).
    private func refreshSelectionImages() {
        let accent = NSColor.controlAccentColor
        for (index, tool) in EditorTool.allCases.enumerated() {
            let base = symbol(tool.symbol, tool.title)
            if index == toolControl.selectedSegment,
               let tinted = base.withSymbolConfiguration(.init(paletteColors: [accent])) {
                tinted.isTemplate = false
                toolControl.setImage(tinted, forSegment: index)
            } else {
                toolControl.setImage(base, forSegment: index)
            }
        }
        refreshColorButton()
    }

    private func observeModel() {
        model.$tool.sink { [weak self] tool in
            self?.toolControl.selectedSegment = EditorTool.allCases.firstIndex(of: tool) ?? -1; self?.refreshSelectionImages() }.store(in: &observations)
        model.$customColor.sink { [weak self] _ in DispatchQueue.main.async { self?.refreshSelectionImages() } }.store(in: &observations)
        model.$colorIndex.sink { [weak self] _ in DispatchQueue.main.async { self?.refreshColorButton() } }.store(in: &observations)
        model.$strokeIndex.sink { [weak self] index in self?.updateStrokeMenus(index) }.store(in: &observations)
        NotificationCenter.default.publisher(for: NSColor.systemColorsDidChangeNotification).sink { [weak self] _ in self?.refreshSelectionImages() }.store(in: &observations)
    }

    @objc private func toolChanged() {
        let index = max(0, toolControl.selectedSegment)
        let tool = EditorTool.allCases[index]
        if tool == .text {
            let wasText = model.tool == .text
            if !wasText { model.tool = .text }
            if wasText && palettePanel != nil && paletteAnchorView === toolControl {
                closePalette()
            } else {
                showFontSizeSlider(underSegment: index)
            }
            return
        }
        closePalette()
        // Clicking the current tool again opens its width menu.
        if tool == model.tool, let menu = strokeMenus[tool] {
            let x = (0..<index).reduce(CGFloat(0)) { $0 + toolControl.width(forSegment: $1) }
            let y = toolControl.isFlipped ? toolControl.bounds.maxY + 6 : -6
            menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: toolControl)
            return
        }
        // Clicking Crop again while cropping applies the crop.
        model.tool = (tool == .crop && model.tool == .crop) ? .select : tool
    }
    // MARK: Color menu

    /// The button: the current color and a small chevron.
    private func refreshColorButton() {
        let color = model.color
        let image = NSImage(size: NSSize(width: 34, height: 20), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 18, height: 18))
            color.setFill(); circle.fill()
            NSColor.black.withAlphaComponent(0.18).setStroke(); circle.lineWidth = 0.75; circle.stroke()
            if let chevron = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold).applying(.init(paletteColors: [.secondaryLabelColor]))) {
                chevron.draw(in: NSRect(x: 23, y: (rect.height - chevron.size.height) / 2, width: chevron.size.width, height: chevron.size.height))
            }
            return true
        }
        image.isTemplate = false
        colorButton.image = image
    }

    /// A slim vertical palette right under the toolbar (a plain panel: a popover's arrow and
    /// placement drift with the toolbar's padding).
    @objc private func showColorMenu() {
        if palettePanel != nil, paletteAnchorView === colorButton { closePalette(); return }
        let view = PaletteView(selected: model.customColor == nil ? model.colorIndex : nil, custom: model.customColor) { [weak self] choice in
            guard let self else { return }
            self.closePalette()
            if let index = choice { self.model.colorIndex = index }
            else { DispatchQueue.main.async { self.showColorPicker() } }
        }
        attach(AnyView(view), to: colorButton, picker: false)
    }

    /// The full color picker, in the same place as the palette.
    private func showColorPicker() {
        pickerState.set(model.color)
        let view = ColorPickerView(state: pickerState)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        attach(AnyView(view), to: colorButton, picker: true)
    }

    /// Shows the minimal font-size slider directly below the Text tool segment.
    private func showFontSizeSlider(underSegment index: Int) {
        let count = CGFloat(max(1, toolControl.segmentCount))
        let segWidth = toolControl.bounds.width / count
        let segRect = NSRect(x: CGFloat(index) * segWidth, y: 0, width: segWidth, height: toolControl.bounds.height)
        attach(AnyView(FontSizeSliderView(model: model)), to: toolControl, rectInView: segRect, picker: false)
    }

    /// Shows `content` in a panel just below the toolbar, centered on `anchorView` (or `rectInView` within it).
    private func attach(_ content: AnyView, to anchorView: NSView, rectInView: NSRect? = nil, picker: Bool) {
        closePalette()
        guard let window = anchorView.window else { return }
        let host = ClearHostingView(rootView: content)
        let size = host.fittingSize
        let localRect = rectInView ?? anchorView.bounds
        let anchorRect = window.convertToScreen(anchorView.convert(localRect, to: nil))
        // The toolbar's bottom edge, not the button's frame (toolbar items are padded);
        // arrowed bubbles tuck directly under the anchor control's bottom edge.
        let topY = rectInView != nil ? anchorRect.minY - 3 : window.convertToScreen(window.contentLayoutRect).maxY - 4
        var x = anchorRect.midX - size.width / 2
        if let screen = window.screen { x = min(max(x, screen.visibleFrame.minX + 6), screen.visibleFrame.maxX - size.width - 6) }
        // Can become key so the hex field accepts typing.
        let panel = FloatingPanel(contentRect: NSRect(x: x, y: topY - size.height, width: size.width, height: size.height), level: .popUpMenu)
        panel.becomesKeyOnlyIfNeeded = true
        panel.hasShadow = anchorView === colorButton
        panel.contentView = host
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        palettePanel = panel
        paletteAnchorView = anchorView
        paletteIsPicker = picker
        // Any click elsewhere, or Esc, closes it (not while the eyedropper is picking).
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] event in
            guard let self, let panel = self.palettePanel, !self.sampling else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.closePalette(); return nil }
                return event
            }
            guard event.window !== panel else { return event }
            let onColorButton = event.window === window && anchorView === self.colorButton
                && self.colorButton.hitTest(self.colorButton.superview?.convert(event.locationInWindow, from: nil) ?? .zero) != nil
            self.closePalette()
            return onColorButton ? nil : event
        }) { paletteMonitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { if self?.sampling == false { self?.closePalette() } }
        }) { paletteMonitors.append(global) }
    }

    private func closePalette() {
        paletteMonitors.forEach(NSEvent.removeMonitor)
        paletteMonitors.removeAll()
        if let palettePanel { palettePanel.parent?.removeChildWindow(palettePanel); palettePanel.orderOut(nil) }
        palettePanel = nil
        paletteAnchorView = nil
        if paletteIsPicker, model.customColor != nil { pickerState.commit() }
        paletteIsPicker = false
    }

    /// Native loupe for sampling any pixel on screen; the popover stays open meanwhile.
    private func sampleScreenColor() {
        sampling = true
        NSColorSampler().show { [weak self] color in
            guard let self else { return }
            self.sampling = false
            guard let color else { return }
            self.pickerState.set(color)
            self.pickerState.changed()
        }
    }

    /// Rainbow ring with the current custom color in the middle; an accent ring marks it as selected.
    private func pickerImage(selected: Bool, size: CGFloat = 18) -> NSImage {
        let current = model.customColor
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: size / 18, y: size / 18)
            let rect = CGRect(x: 0, y: 0, width: 18, height: 18)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let outer: CGFloat = selected ? 7 : 7.5
            let segments = 36
            for i in 0..<segments {
                let start = CGFloat(i) / CGFloat(segments) * .pi * 2, end = CGFloat(i + 1) / CGFloat(segments) * .pi * 2 + 0.02
                context.move(to: center)
                context.addArc(center: center, radius: outer, startAngle: start, endAngle: end, clockwise: false)
                context.setFillColor(NSColor(hue: CGFloat(i) / CGFloat(segments), saturation: 0.85, brightness: 1, alpha: 1).cgColor)
                context.fillPath()
            }
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            context.fillEllipse(in: CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9))
            if let current {
                context.setFillColor(current.cgColor)
                context.fillEllipse(in: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7))
            }
            if selected {
                context.setStrokeColor(NSColor.controlAccentColor.cgColor)
                context.setLineWidth(1.5)
                context.strokeEllipse(in: rect.insetBy(dx: 0.75, dy: 0.75))
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: Stroke menus

    /// Tools with a line width (or text size) open a width menu when clicked again.
    private static let strokeTools: [EditorTool] = [.rectangle, .ellipse, .line, .arrow]
    private static let strokeWidths: [CGFloat] = [2.0, 3.5, 5.5]

    private func attachStrokeMenus() {
        for tool in Self.strokeTools {
            guard let index = EditorTool.allCases.firstIndex(of: tool) else { continue }
            let menu = NSMenu()
            let titles = tool == .text ? ["小号文字", "中号文字", "大号文字"] : ["细", "中", "粗"]
            for (level, title) in titles.enumerated() {
                let entry = NSMenuItem(title: title, action: #selector(strokePicked(_:)), keyEquivalent: "")
                entry.target = self
                entry.tag = index * 10 + level
                if tool != .text { entry.image = Self.strokeImage(Self.strokeWidths[level]) }
                menu.addItem(entry)
            }
            strokeMenus[tool] = menu
        }
    }

    private func updateStrokeMenus(_ level: Int) {
        for menu in strokeMenus.values {
            menu.items.forEach { $0.state = $0.tag % 10 == level ? .on : .off }
        }
    }

    @objc private func strokePicked(_ sender: NSMenuItem) {
        let level = sender.tag % 10
        let tool = EditorTool.allCases[sender.tag / 10]
        model.strokeIndex = level
        if model.tool != tool && model.selected == nil { model.tool = tool }
    }
}

// MARK: - Content

struct EditorView: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            EditorCanvasRepresentable(model: model)
            if model.tool == .crop {
                // Return or clicking the crop tool again applies; this only resets.
                Button("还原") { model.resetCrop() }
                    .controlSize(.large)
                    .padding(18)
                    .transition(.opacity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeOut(duration: 0.15), value: model.tool)
    }
}


private extension NSView {
    func firstDescendant<T: NSView>(_ type: T.Type) -> T? {
        for view in subviews {
            if let match = view as? T ?? view.firstDescendant(type) { return match }
        }
        return nil
    }
}

/// Minimal pure-white bubble popover with a top arrow pointing to the Text tool: one clean slider + current font size.
private struct FontSizeSliderView: View {
    @ObservedObject var model: EditorModel
    private let arrowHeight: CGFloat = 7

    var body: some View {
        let bubble = PopoverBubbleShape(cornerRadius: 12, arrowWidth: 14, arrowHeight: arrowHeight)
        HStack(spacing: 10) {
            // Omit `step:` so AppKit does not draw 111 tick marks under the track; EditorModel rounds to integer.
            Slider(value: $model.textFontSize, in: 10...120) { editing in
                model.setFontSizeDragging(editing)
            }
            .controlSize(.small)
            .frame(width: 140)
            Text("\(Int(model.textFontSize.rounded()))")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.black.opacity(0.85))
                .frame(minWidth: 26, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.top, arrowHeight + 9)
        .padding(.bottom, 9)
        .background(
            bubble
                .fill(Color.white)
                .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        )
        .overlay(
            bubble
                .stroke(Color.black.opacity(0.09), lineWidth: 0.5)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
    }
}

private struct PopoverBubbleShape: Shape {
    var cornerRadius: CGFloat
    var arrowWidth: CGFloat
    var arrowHeight: CGFloat

    func path(in rect: CGRect) -> Path {
        let top = rect.minY + arrowHeight
        let r = min(cornerRadius, rect.width / 4, (rect.height - arrowHeight) / 2)
        let midX = rect.midX
        let halfW = arrowWidth / 2

        var p = Path()
        p.move(to: CGPoint(x: rect.minX + r, y: top))
        p.addLine(to: CGPoint(x: midX - halfW, y: top))
        p.addLine(to: CGPoint(x: midX, y: rect.minY))
        p.addLine(to: CGPoint(x: midX + halfW, y: top))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: top))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: top + r), control: CGPoint(x: rect.maxX, y: top))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: top + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: top), control: CGPoint(x: rect.minX, y: top))
        p.closeSubpath()
        return p
    }
}

/// The palette popover: one column of swatches, a divider, and the color picker.
private struct PaletteView: View {
    let selected: Int?
    let custom: NSColor?
    /// A palette index, or nil for "open the color picker".
    let pick: (Int?) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach(EditorModel.palette.indices, id: \.self) { index in
                Button { pick(index) } label: {
                    Circle()
                        .fill(Color(nsColor: EditorModel.palette[index]))
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 0.75))
                        .frame(width: 26, height: 26)
                        .padding(3)
                        .overlay(Circle().strokeBorder(selected == index ? Color.accentColor : .clear, lineWidth: 2))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(EditorModel.paletteNames[index])
            }
            Divider().frame(width: 20)
            Button { pick(nil) } label: {
                ZStack {
                    Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                    Circle().fill(Color(nsColor: .windowBackgroundColor)).frame(width: 12, height: 12)
                    if let custom { Circle().fill(Color(nsColor: custom)).frame(width: 9, height: 9) }
                }
                .frame(width: 26, height: 26)
                .padding(3)
                .overlay(Circle().strokeBorder(custom != nil ? Color.accentColor : .clear, lineWidth: 2))
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("调色板：选择任意颜色")
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 10)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
