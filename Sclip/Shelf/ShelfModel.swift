import AppKit
import ImageIO
import QuickLookUI
import UniformTypeIdentifiers

struct ShelfItem: Identifiable, Equatable {
    let id: UUID
    let url: URL
    /// Inode-based reference for non-managed Finder files so moves/renames are tracked automatically.
    let fileReferenceURL: URL?
    /// True when Sclip created this file under its cache folder (e.g. promised image/text/URL drop).
    let isManagedCopy: Bool
    let name: String
    let isImage: Bool

    init(url: URL, isManagedCopy: Bool = false) {
        self.id = UUID()
        self.url = url
        self.fileReferenceURL = isManagedCopy ? nil : (url as NSURL).fileReferenceURL()
        self.isManagedCopy = isManagedCopy
        self.name = url.lastPathComponent
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        self.isImage = type?.conforms(to: .image) == true
    }

    /// Resolves to the file's current path on disk (following Finder moves/renames when possible).
    var resolvedURL: URL {
        if let ref = fileReferenceURL, let pathURL = (ref as NSURL).filePathURL,
           FileManager.default.fileExists(atPath: pathURL.path) {
            return pathURL
        }
        return url
    }

    var existsOnDisk: Bool {
        FileManager.default.fileExists(atPath: resolvedURL.path)
    }
}

/// The contents of the notch shelf. All file-system work (cloning, icon lookup, decoding) happens off the main thread.
@MainActor
final class ShelfModel {
    /// Newest first.
    private(set) var items: [ShelfItem] = []
    /// Drops whose files are still being written (promised files, image data).
    private(set) var receiving: [UUID] = []
    var onChange: (() -> Void)?
    var onThumbnailReady: ((UUID, NSImage) -> Void)?
    private var thumbnails: [UUID: NSImage] = [:]

    var count: Int { items.count + receiving.count }
    var isEmpty: Bool { count == 0 }

    func beginReceiving() -> UUID {
        let token = UUID()
        receiving.insert(token, at: 0)
        onChange?()
        // A source app that never delivers must not leave a spinner behind forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            self?.finishReceiving(token, with: [])
        }
        return token
    }

    func finishReceiving(_ token: UUID, with newItems: [ShelfItem]) {
        let known = receiving.contains(token)
        receiving.removeAll { $0 == token }
        if !insert(newItems), known { onChange?() }
    }

    @discardableResult
    private func insert(_ newItems: [ShelfItem]) -> Bool {
        var paths = Set(items.map { $0.url.standardizedFileURL.path })
        let fresh = newItems.filter { paths.insert($0.url.standardizedFileURL.path).inserted }
        guard !fresh.isEmpty else { return false }
        items.insert(contentsOf: fresh, at: 0)
        fresh.forEach(loadThumbnail)
        onChange?()
        return true
    }

    func remove(ids: Set<UUID>, deleteManagedFiles: Bool = true) {
        let removed = items.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        items.removeAll { ids.contains($0.id) }
        removed.forEach { thumbnails[$0.id] = nil }
        if deleteManagedFiles {
            let files = removed.filter(\.isManagedCopy).map(\.url)
            Task.detached(priority: .utility) { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        }
        onChange?()
    }

    func clear() { remove(ids: Set(items.map(\.id))) }

    func thumbnail(for id: UUID) -> NSImage? { thumbnails[id] }

    private func loadThumbnail(for item: ShelfItem) {
        let id = item.id, url = item.url, isImage = item.isImage
        Task.detached(priority: .userInitiated) { [weak self] in
            let image: NSImage
            if isImage, let decoded = Self.decodeImageThumbnail(at: url) {
                image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
            } else {
                image = NSWorkspace.shared.icon(forFile: url.path)
                image.size = NSSize(width: 64, height: 64)
            }
            await self?.store(image, for: id)
        }
    }

    private func store(_ image: NSImage, for id: UUID) {
        guard items.contains(where: { $0.id == id }) else { return }
        thumbnails[id] = image
        onThumbnailReady?(id, image)
    }

    nonisolated private static func decodeImageThumbnail(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 192,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

// MARK: - Actions & Quick Look

@MainActor
enum ShelfActions {
    private static func existingURLs(for items: [ShelfItem]) -> [URL] {
        let urls = items.map(\.resolvedURL).filter { FileManager.default.fileExists(atPath: $0.path) }
        if urls.isEmpty && !items.isEmpty {
            Toast.shared.error("原文件已被删除或无法访问")
        }
        return urls
    }

    static func copy(_ items: [ShelfItem]) {
        let urls = existingURLs(for: items)
        guard !urls.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        Toast.shared.show(urls.count == 1 ? "已拷贝「\(urls[0].lastPathComponent)」" : "已拷贝 \(urls.count) 个文件")
    }

    static func airDrop(_ items: [ShelfItem]) {
        let urls = existingURLs(for: items)
        guard !urls.isEmpty else { return }
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: urls) else {
            Toast.shared.error("当前无法使用隔空投送")
            return
        }
        service.perform(withItems: urls)
    }

    static func standardShareMenuItem(for items: [ShelfItem]) -> NSMenuItem? {
        let urls = items.map(\.resolvedURL).filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { return nil }
        let picker = NSSharingServicePicker(items: urls)
        let menuItem = picker.standardShareMenuItem
        menuItem.title = "共享"
        return menuItem
    }

    static func open(_ items: [ShelfItem]) {
        let urls = existingURLs(for: items)
        urls.forEach { NSWorkspace.shared.open($0) }
    }

    static func open(_ items: [ShelfItem], withApplication appURL: URL) {
        let urls = existingURLs(for: items)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    static func applications(toOpen items: [ShelfItem]) -> (defaultApp: URL?, others: [URL]) {
        let urls = items.map(\.resolvedURL).filter { FileManager.default.fileExists(atPath: $0.path) }
        guard let first = urls.first else { return (nil, []) }
        let workspace = NSWorkspace.shared
        let defaultApp = workspace.urlForApplication(toOpen: first)?.standardizedFileURL
        var common = Set(workspace.urlsForApplications(toOpen: first).map(\.standardizedFileURL))
        for url in urls.dropFirst() {
            common.formIntersection(workspace.urlsForApplications(toOpen: url).map(\.standardizedFileURL))
        }
        if let defaultApp { common.remove(defaultApp) }
        let sorted = common.sorted {
            let lhs = FileManager.default.displayName(atPath: $0.path)
            let rhs = FileManager.default.displayName(atPath: $1.path)
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
        return (defaultApp, sorted)
    }

    static func revealInFinder(_ items: [ShelfItem]) {
        let urls = existingURLs(for: items)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    static func quickLook(_ items: [ShelfItem]) {
        let urls = existingURLs(for: items)
        guard !urls.isEmpty else { return }
        ShelfQuickLook.shared.preview(urls)
    }
}

@MainActor
final class ShelfQuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = ShelfQuickLook()
    private var urls: [URL] = []

    func preview(_ urls: [URL]) {
        self.urls = urls
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { urls[index] as NSURL }
    }
}

// MARK: - Native Context Menu (with app icons for Open With & Share)

@MainActor
final class ShelfContextMenu: NSObject {
    private var handlers: [() -> Void] = []

    func build(targetItems: [ShelfItem], allItems: [ShelfItem], singleItem: ShelfItem? = nil,
               onRemove: (([ShelfItem]) -> Void)? = nil, onClearAll: (() -> Void)? = nil) -> NSMenu {
        handlers.removeAll()
        let menu = NSMenu()
        menu.autoenablesItems = false

        if !targetItems.isEmpty {
            if let singleItem {
                addItem(to: menu, title: "拷贝", symbol: "doc.on.doc") { ShelfActions.copy([singleItem]) }
                if allItems.count > 1 {
                    addItem(to: menu, title: "拷贝全部（\(allItems.count) 项）", symbol: "doc.on.doc.fill") { ShelfActions.copy(allItems) }
                }
            } else {
                let copyTitle = targetItems.count > 1 ? "拷贝全部（\(targetItems.count) 项）" : "拷贝"
                addItem(to: menu, title: copyTitle, symbol: "doc.on.doc") { ShelfActions.copy(targetItems) }
            }

            addItem(to: menu, title: "隔空投送", symbol: "airplayaudio") { ShelfActions.airDrop(targetItems) }

            if let shareItem = ShelfActions.standardShareMenuItem(for: targetItems) {
                menu.addItem(shareItem)
            }

            menu.addItem(.separator())

            addItem(to: menu, title: "打开", symbol: "arrow.up.forward.app") { ShelfActions.open(targetItems) }

            let apps = ShelfActions.applications(toOpen: targetItems)
            if apps.defaultApp != nil || !apps.others.isEmpty {
                let openWithItem = NSMenuItem(title: "打开方式", action: nil, keyEquivalent: "")
                openWithItem.image = NSImage(systemSymbolName: "app.badge", accessibilityDescription: nil)
                let openWithMenu = NSMenu()
                if let defaultApp = apps.defaultApp {
                    let name = FileManager.default.displayName(atPath: defaultApp.path)
                    openWithMenu.addItem(makeItem(title: "\(name)（默认）", image: appIcon(for: defaultApp)) {
                        ShelfActions.open(targetItems, withApplication: defaultApp)
                    })
                    if !apps.others.isEmpty { openWithMenu.addItem(.separator()) }
                }
                for appURL in apps.others.prefix(15) {
                    let name = FileManager.default.displayName(atPath: appURL.path)
                    openWithMenu.addItem(makeItem(title: name, image: appIcon(for: appURL)) {
                        ShelfActions.open(targetItems, withApplication: appURL)
                    })
                }
                openWithItem.submenu = openWithMenu
                menu.addItem(openWithItem)
            }

            addItem(to: menu, title: "快速查看", symbol: "eye") { ShelfActions.quickLook(targetItems) }
            addItem(to: menu, title: "在访达中显示", symbol: "folder") { ShelfActions.revealInFinder(targetItems) }

            menu.addItem(.separator())

            if let singleItem, let onRemove {
                addItem(to: menu, title: "从中转站移除", symbol: "minus.circle") { onRemove([singleItem]) }
            }
        }

        if let onClearAll, !allItems.isEmpty {
            addItem(to: menu, title: "清空中转站", symbol: "trash") { onClearAll() }
        }
        return menu
    }

    private func addItem(to menu: NSMenu, title: String, symbol: String, action: @escaping () -> Void) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        menu.addItem(makeItem(title: title, image: image, action: action))
    }

    private func makeItem(title: String, image: NSImage?, action: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
        item.target = self
        item.tag = handlers.count
        item.image = image
        handlers.append(action)
        return item
    }

    private func appIcon(for url: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    @objc private func invoke(_ sender: NSMenuItem) {
        guard handlers.indices.contains(sender.tag) else { return }
        handlers[sender.tag]()
    }
}
