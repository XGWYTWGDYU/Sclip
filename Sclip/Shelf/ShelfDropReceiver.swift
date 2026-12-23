import AppKit
import Darwin

/// Turns a dropped pasteboard into shelf items. Only what must happen before the drop returns runs on the main
/// thread; writing, cloning and inspecting files is done in the background.
@MainActor
final class ShelfDropReceiver {
    static let acceptedTypes: [NSPasteboard.PasteboardType] = {
        let types: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .png, .tiff, .string] + encodedImageTypes.map(\.type)
        return types + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }()

    private static let encodedImageTypes: [(type: NSPasteboard.PasteboardType, ext: String)] = [
        (.png, "png"),
        (.init("public.jpeg"), "jpg"),
        (.init("org.webmproject.webp"), "webp"),
        (.init("com.compuserve.gif"), "gif"),
        (.init("public.heic"), "heic")
    ]

    private let model: ShelfModel
    private let fileQueue = DispatchQueue(label: "app.sclip.shelf.files", qos: .userInitiated)
    private let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.sclip.shelf.filePromise"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(model: ShelfModel) { self.model = model }

    /// Files of a previous session; the shelf always starts empty.
    static func cleanStaleFiles() {
        try? FileManager.default.removeItem(at: AppPaths.current.shelf)
        try? FileManager.default.createDirectory(at: AppPaths.current.shelf, withIntermediateDirectories: true)
    }

    func receive(from pasteboard: NSPasteboard) -> Bool {
        // 1. Files on disk. Finder files are referenced in place; browser temp files are cloned before they vanish.
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            process { directory in
                urls.compactMap { url in
                    if Self.isEphemeral(url.path), let copy = Self.clone(url, into: directory) { return ShelfItem(url: copy, isManagedCopy: true) }
                    return FileManager.default.fileExists(atPath: url.path) ? ShelfItem(url: url) : nil
                }
            }
            return true
        }

        // 2. Promised files (images dragged from Chrome and Safari, Photos, Mail). The source app writes them after the drop.
        if let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver], !receivers.isEmpty {
            for receiver in receivers {
                // One folder per promise, so equal names never overwrite each other.
                guard let directory = Self.makeFolder() else { continue }
                let token = model.beginReceiving()
                receiver.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: promiseQueue) { [weak self] url, error in
                    let item = error == nil ? ShelfItem(url: url, isManagedCopy: true) : nil
                    Task { @MainActor [weak self] in self?.finish(token, item.map { [$0] } ?? []) }
                }
            }
            return true
        }

        // 3. Raw image data without a file (Firefox, canvas images).
        for (type, ext) in Self.encodedImageTypes {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                process { Self.write(data, name: FileNamer.name(prefix: "图片", ext: ext), in: $0).map { [$0] } ?? [] }
                return true
            }
        }
        if let tiff = pasteboard.data(forType: .tiff), !tiff.isEmpty {
            process { directory in
                guard let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return [] }
                return Self.write(png, name: FileNamer.name(prefix: "图片", ext: "png"), in: directory).map { [$0] } ?? []
            }
            return true
        }

        // 4. Links become .webloc files.
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
           let link = urls.first(where: { $0.scheme == "http" || $0.scheme == "https" }),
           let data = try? PropertyListSerialization.data(fromPropertyList: ["URL": link.absoluteString], format: .xml, options: 0) {
            process { Self.write(data, name: "\(link.host ?? "链接").webloc", in: $0).map { [$0] } ?? [] }
            return true
        }

        // 5. Text becomes a .txt file.
        if let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            process { Self.write(Data(text.utf8), name: FileNamer.name(prefix: "文本", ext: "txt"), in: $0).map { [$0] } ?? [] }
            return true
        }
        return false
    }

    /// Runs `work` in the background with a fresh staging folder while the shelf shows a loading tile.
    private func process(_ work: @escaping @Sendable (URL) -> [ShelfItem]) {
        let token = model.beginReceiving()
        fileQueue.async { [weak self] in
            let items = Self.makeFolder().map(work) ?? []
            Task { @MainActor [weak self] in self?.finish(token, items) }
        }
    }

    private func finish(_ token: UUID, _ items: [ShelfItem]) {
        model.finishReceiving(token, with: items)
        if items.isEmpty { Toast.shared.error("无法接收拖入的内容") }
    }

    nonisolated private static func makeFolder() -> URL? {
        let folder = AppPaths.current.shelf.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return nil }
        return folder
    }

    nonisolated private static func isEphemeral(_ path: String) -> Bool {
        ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains(where: path.hasPrefix)
            || path.contains("/Library/Caches/")
    }

    /// An APFS clone is instant regardless of size; other volumes fall back to a copy.
    nonisolated private static func clone(_ source: URL, into folder: URL) -> URL? {
        let destination = FileNamer.unique(folder, source.lastPathComponent)
        if clonefile(source.path, destination.path, 0) == 0 { return destination }
        do { try FileManager.default.copyItem(at: source, to: destination) } catch { return nil }
        return destination
    }

    nonisolated private static func write(_ data: Data, name: String, in folder: URL) -> ShelfItem? {
        let url = FileNamer.unique(folder, name)
        do { try data.write(to: url) } catch { return nil }
        return ShelfItem(url: url, isManagedCopy: true)
    }
}
