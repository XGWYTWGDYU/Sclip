import AppKit
import AVKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

@MainActor
final class VideoEditorWindowController: NSWindowController, NSWindowDelegate {
    private static var open: [VideoEditorWindowController] = []
    private let model: VideoEditorModel
    private let item: CaptureItem?
    /// A file opened with Sclip (not a recording): saved in place or elsewhere, never returned to a card.
    private let fileURL: URL?
    private var onFinish: ((URL?) -> Void)?
    private var keyMonitor: Any?
    private var savedRevision = 0
    private var closingAfterSave = false
    private var exporting = false { didSet { exportState.busy = exporting } }
    private let exportState = ExportState()

    /// `finish` receives the exported file on Done, or nil when the editor is closed.
    static func edit(_ item: CaptureItem, finish: @escaping (URL?) -> Void) {
        guard let url = item.videoURL else { return }
        if let existing = open.first(where: { $0.item === item }) { existing.window?.makeKeyAndOrderFront(nil); return }
        present(VideoEditorWindowController(url: url, item: item, fileURL: nil, finish: finish))
    }

    /// Opens a video file from Finder ("Open With Sclip").
    static func open(file url: URL) {
        if let existing = open.first(where: { $0.fileURL == url }) { existing.window?.makeKeyAndOrderFront(nil); return }
        present(VideoEditorWindowController(url: url, item: nil, fileURL: url, finish: nil))
    }

    private static func present(_ controller: VideoEditorWindowController) {
        open.append(controller)
        DockPresence.show(controller)
        AppActivation.bringForward(controller.window)
    }

    private init(url: URL, item: CaptureItem?, fileURL: URL?, finish: ((URL?) -> Void)?) {
        self.item = item
        self.fileURL = fileURL
        onFinish = finish
        model = VideoEditorModel(url: url)
        let screen = NSScreen.containing(NSEvent.mouseLocation) ?? NSScreen.main!
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(1180, screen.visibleFrame.width * 0.86), height: min(820, screen.visibleFrame.height * 0.88)),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 760, height: 560)
        window.isReleasedWhenClosed = false
        window.title = item?.fileName ?? url.lastPathComponent
        if let fileURL { window.representedURL = fileURL }
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: VideoEditorView(model: model, export: exportState))
        // Buttons at the right end of a unified toolbar: Save for files, Save As / Done for recordings.
        let toolbar = NSToolbar(identifier: "SclipVideoEditor")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        installKeys()
        Task { await model.load() }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Space play/pause, C scissors, ⌘B split at playhead, ⌫ delete, ⇧⌫ ripple delete, ←/→ frame, ⇧←/→ second,
    /// ↑/↓ previous/next edit, Home/End, ⌘= / ⌘- zoom, ⌘Z / ⇧⌘Z undo/redo.
    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, !self.exporting, !(self.window?.firstResponder is NSTextView) else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = event.charactersIgnoringModifiers?.lowercased()
            let model = self.model
            // While cropping, only Esc (cancel) is handled here; Return reaches the crop editor's button.
            if model.cropSession != nil {
                if event.keyCode == 53 { model.cropSession = nil; return nil }
                return event
            }
            switch (event.keyCode, modifiers, key) {
            case (49, [], _): model.togglePlay()
            case (51, [], _), (117, [], _): model.deleteSelected(ripple: false)
            case (51, .shift, _), (117, .shift, _): model.deleteSelected(ripple: true)
            case (123, [], _): model.step(frames: -1)
            case (124, [], _): model.step(frames: 1)
            case (123, .shift, _): model.seek(to: model.playhead - 1)
            case (124, .shift, _): model.seek(to: model.playhead + 1)
            case (126, [], _): model.jumpToEdit(forward: false)
            case (125, [], _): model.jumpToEdit(forward: true)
            case (115, [], _): model.seek(to: 0)
            case (119, [], _): model.seek(to: model.duration)
            case (_, .command, "b"): model.split()
            case (_, [], "c"): model.cutMode.toggle()
            case (_, .command, "="), (_, [.command, .shift], "="): model.zoom = min(40, model.zoom * 1.5)
            case (_, .command, "-"): model.zoom = max(1, model.zoom / 1.5)
            case (53, [], _):
                if model.live != nil { model.cancelDrag() }
                else if model.cutMode { model.cutMode = false }
                else if model.selection != nil { model.selection = nil }
                else { return event }
            case (_, .command, "z"): model.undo()
            case (_, [.command, .shift], "z"): model.redo()
            default: return event
            }
            return nil
        }
    }

    private var sourceURL: URL { fileURL ?? item?.videoURL ?? model.url }
    fileprivate var isFileEditor: Bool { fileURL != nil }
    @objc fileprivate func saveFromToolbar() { save() }
    @objc fileprivate func saveAsFromToolbar() { saveAs() }
    @objc fileprivate func doneFromToolbar() { done() }
    private var fileType: AVFileType { sourceURL.pathExtension.lowercased() == "mov" ? .mov : .mp4 }
    private var isDirty: Bool { model.revision != savedRevision }

    @objc private func done() {
        guard !exporting else { return }
        model.pause()
        // Nothing was edited: keep the recording as it is.
        guard model.revision != 0 else { window?.close(); return }
        exporting = true
        let source = sourceURL
        let destination = source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString.prefix(8) + "-" + source.deletingPathExtension().lastPathComponent + (fileType == .mov ? ".mov" : ".mp4"))
        Task {
            do {
                try await model.export(to: destination, fileType: fileType)
                exporting = false
                let callback = onFinish
                onFinish = nil
                window?.close()
                callback?(destination)
            } catch {
                exporting = false
                Toast.shared.error("导出失败：\(error.localizedDescription)")
            }
        }
    }

    /// Files: overwrite the original or save a copy.
    @objc private func save() {
        guard let window, !exporting else { return }
        model.pause()
        let alert = NSAlert()
        alert.messageText = "保存「\(sourceURL.lastPathComponent)」"
        alert.informativeText = "可以覆盖原文件，或另存为新文件。"
        alert.addButton(withTitle: "覆盖原文件")
        alert.addButton(withTitle: "另存为…")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn: self.overwrite()
            case .alertSecondButtonReturn: DispatchQueue.main.async { self.saveAs() }
            default: self.closingAfterSave = false
            }
        }
    }

    private func overwrite() {
        let original = sourceURL
        let temporary = original.deletingLastPathComponent().appendingPathComponent(".sclip-" + UUID().uuidString.prefix(8) + "." + original.pathExtension)
        exporting = true
        Task { @MainActor in
            do {
                try await model.export(to: temporary, fileType: fileType)
                _ = try FileManager.default.replaceItemAt(original, withItemAt: temporary)
                savedRevision = model.revision
                Toast.shared.show("已保存「\(original.lastPathComponent)」")
                exporting = false
                if closingAfterSave { window?.close() }
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                exporting = false
                closingAfterSave = false
                Toast.shared.error("保存失败：\(error.localizedDescription)")
            }
        }
    }

    @objc private func saveAs() {
        guard let window, !exporting else { return }
        model.pause()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [fileType == .mov ? .quickTimeMovie : .mpeg4Movie]
        panel.nameFieldStringValue = item?.fileName ?? sourceURL.deletingPathExtension().lastPathComponent + " 编辑." + (fileType == .mov ? "mov" : "mp4")
        panel.directoryURL = fileURL?.deletingLastPathComponent() ?? Preferences.shared.saveFolder
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else { self.closingAfterSave = false; return }
            self.exporting = true
            Task { @MainActor in
                do {
                    try await self.model.export(to: url, fileType: self.fileType)
                    self.savedRevision = self.model.revision
                    Toast.shared.show("已保存「\(url.lastPathComponent)」")
                    self.exporting = false
                    if self.closingAfterSave { self.window?.close() }
                } catch {
                    self.exporting = false
                    self.closingAfterSave = false
                    Toast.shared.error("导出失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// Files with unsaved edits ask before closing.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard fileURL != nil, isDirty, !exporting else { return !exporting }
        let alert = NSAlert()
        alert.messageText = "要保存对「\(sourceURL.lastPathComponent)」的更改吗？"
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
                self.savedRevision = self.model.revision
                sender.close()
            default: break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        model.pause()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        let callback = onFinish
        onFinish = nil
        callback?(nil)
        Self.open.removeAll { $0 === self }
        DockPresence.hide(self)
    }
}

@MainActor
final class ExportState: ObservableObject {
    @Published var busy = false
}

private extension NSToolbarItem.Identifier {
    static let videoSave = Self("videoSave"), videoSaveAs = Self("videoSaveAs"), videoDone = Self("videoDone")
}

extension VideoEditorWindowController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        isFileEditor ? [.flexibleSpace, .videoSave] : [.flexibleSpace, .videoSaveAs, .videoDone]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        let button: NSButton
        switch identifier {
        case .videoSave:
            button = NSButton(title: "保存…", target: self, action: #selector(saveFromToolbar))
            button.keyEquivalent = "s"
            button.keyEquivalentModifierMask = .command
        case .videoSaveAs:
            button = NSButton(title: "另存为…", target: self, action: #selector(saveAsFromToolbar))
        case .videoDone:
            button = NSButton(title: "完成", target: self, action: #selector(doneFromToolbar))
            button.keyEquivalent = "\r"
            button.keyEquivalentModifierMask = .command
        default:
            return nil
        }
        button.bezelStyle = .push
        item.view = button
        item.label = button.title
        return item
    }
}
