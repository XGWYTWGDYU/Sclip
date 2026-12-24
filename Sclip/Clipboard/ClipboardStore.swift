import AppKit
import Combine
import CryptoKit
import UniformTypeIdentifiers

struct ClipItem: Codable, Identifiable, Equatable {
    /// `capture`: a screenshot or recording whose floating card was closed. `translation`: a translated text with its results.
    enum Kind: String, Codable { case text, link, image, file, capture, translation }
    struct Translation: Codable, Equatable { var provider: String; var text: String }
    let id: UUID
    var date: Date
    var kind: Kind
    var text: String
    var files: [String] = []
    var hasRTF = false
    var hasHTML = false
    var imageWidth = 0
    var imageHeight = 0
    var sourceBundleID: String?
    var sourceName: String?
    /// Favorite ("收藏"). Stored as `pinned` so existing histories keep their marks.
    var pinned = false
    var isFavorite: Bool { pinned }
    static let universalClipboard = "sclip.universal-clipboard"
    static let universalClipboardName = "通用剪贴板"
    /// Items from another device; older entries were recorded as coming from loginwindow.
    var isFromOtherDevice: Bool { sourceBundleID == Self.universalClipboard || sourceBundleID == "com.apple.loginwindow" }
    var displaySource: String { isFromOtherDevice ? Self.universalClipboardName : (sourceName ?? "未知来源") }
    var signature: String
    /// Text recognized in an image clip: nil until OCR has run, empty when the image has no text.
    var ocrText: String?
    /// Captures: the stored media file inside the item's folder, and whether it is a recording.
    var mediaFile: String?
    var isVideo: Bool?
    var duration: Double?
    /// Translations: "英语 → 简体中文" and one result per service.
    var languages: String?
    var translations: [Translation]?

    /// Screenshots and translations are Sclip's own records, kept apart from what was copied.
    var isArchive: Bool { kind == .capture || kind == .translation }
    var isRecording: Bool { isVideo == true }
    var bestTranslation: String? { translations?.first { !$0.text.isEmpty }?.text }

    var url: URL? {
        guard kind == .link else { return nil }
        return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    var fileURLs: [URL] { files.map { URL(fileURLWithPath: $0) } }
    var title: String {
        switch kind {
        case .image: return "图片 \(imageWidth) × \(imageHeight)"
        case .file: return files.count == 1 ? (files[0] as NSString).lastPathComponent : "\(files.count) 个文件"
        case .capture: return isRecording ? "录屏 \(imageWidth) × \(imageHeight)" : "截图 \(imageWidth) × \(imageHeight)"
        default: return text
        }
    }
}

/// Clipboard history on disk: an index plus one folder of blobs per item, under Application Support.
@MainActor
final class ClipboardStore: ObservableObject {
    static let shared = ClipboardStore()
    @Published private(set) var items: [ClipItem] = []
    private let root = AppPaths.current.clipboard
    private let promiseStagingRoot = AppPaths.current.caches.appendingPathComponent("PromisedClipboard", isDirectory: true)
    private let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.sclip.clipboard.filePromise"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .utility
        return queue
    }()
    private var saveTask: Task<Void, Never>?
    private var thumbnails: [UUID: NSImage] = [:]
    /// Disk usage per item folder. A record's files never change once it is listed.
    private var byteCounts: [UUID: Int] = [:]

    nonisolated private static let maxPromisedFileCount = 10
    nonisolated private static let maxPromisedFileBytes = 25 * 1024 * 1024
    nonisolated private static let maxPromisedTotalBytes = 50 * 1024 * 1024
    nonisolated private static let promisedReceiveTimeoutNanoseconds: UInt64 = 15_000_000_000
    private static let promisedFileTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type"),
        NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"),
        NSPasteboard.PasteboardType("NSFilesPromisePboardType")
    ]

    private var indexURL: URL { root.appendingPathComponent("index.json") }
    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func imageURL(_ id: UUID) -> URL { folder(id).appendingPathComponent("image.png") }
    /// The screenshot or recording file of a capture item.
    func mediaURL(_ item: ClipItem) -> URL { item.mediaFile.map { folder(item.id).appendingPathComponent($0) } ?? imageURL(item.id) }

    func load() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: promiseStagingRoot)
        if let data = try? Data(contentsOf: indexURL), let decoded = try? JSONDecoder().decode([ClipItem].self, from: data) { items = decoded }
        prune()
        // Images copied before OCR existed (or while it was unavailable) are recognized in the background.
        items.filter { ($0.kind == .image || ($0.kind == .capture && !$0.isRecording)) && $0.ocrText == nil }.prefix(300).forEach { enqueueOCR($0.id) }
    }

    // MARK: Image text

    private var ocrQueue: [UUID] = []
    private var ocrRunning = false

    /// Recognizes text in image clips one at a time with the offline OCR, so it can be searched.
    func enqueueOCR(_ id: UUID) {
        guard !ocrQueue.contains(id) else { return }
        ocrQueue.append(id)
        runOCRQueue()
    }

    private func runOCRQueue() {
        guard !ocrRunning, !ocrQueue.isEmpty else { return }
        let id = ocrQueue.removeFirst()
        guard let item = items.first(where: { $0.id == id && $0.ocrText == nil }), let data = try? Data(contentsOf: mediaURL(item)) else { runOCRQueue(); return }
        ocrRunning = true
        Task { @MainActor in
            let text = await Self.recognize(data)
            if let text, let index = items.firstIndex(where: { $0.id == id }) {
                items[index].ocrText = text
                scheduleSave()
            }
            ocrRunning = false
            runOCRQueue()
        }
    }

    /// The recognized text, "" when the image has none, nil when OCR failed.
    private static func recognize(_ data: Data) async -> String? {
        do { return try await TextRecognizer.recognize(data).text }
        catch {
            if error.localizedDescription.contains("未识别到文字") { return "" }
            return nil
        }
    }

    /// "拷贝图片中的文本": uses the stored result, or recognizes the image right away.
    func copyImageText(_ item: ClipItem) {
        func deliver(_ text: String?) {
            guard let text else { Toast.shared.error("无法识别图片中的文字，请检查设置中的离线 OCR。"); return }
            guard !text.isEmpty else { Toast.shared.show("图片中没有识别到文字", symbol: "text.viewfinder", tint: .secondary); return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            Toast.shared.show("已拷贝图片中的文本")
        }
        if let current = items.first(where: { $0.id == item.id })?.ocrText { deliver(current); return }
        guard let data = try? Data(contentsOf: mediaURL(item)) else { return }
        Toast.shared.show("正在识别文字…", symbol: "text.viewfinder", tint: .blue, duration: 30)
        Task { @MainActor in
            let text = await Self.recognize(data)
            if let text, let index = items.firstIndex(where: { $0.id == item.id }) { items[index].ocrText = text; scheduleSave() }
            deliver(text)
        }
    }

    /// Size of the stored image file, for the card footer.
    func imageByteCount(_ item: ClipItem) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: mediaURL(item).path)[.size] as? Int) ?? nil
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = items
        let url = indexURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: Capturing

    /// Reads the general pasteboard into a new history item; identical content moves to the top instead.
    @discardableResult
    func capture(_ pasteboard: NSPasteboard, source: NSRunningApplication?) -> ClipItem? {
        let types = pasteboard.types ?? []
        let typeSet = Set(types)
        let id = UUID()
        var item: ClipItem?
        var blobs: [(String, Data)] = []

        let hasPromisedFiles = !typeSet.isDisjoint(with: Self.promisedFileTypes)
        if !hasPromisedFiles, typeSet.contains(.fileURL),
           let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            let paths = urls.map(\.path)
            item = ClipItem(id: id, date: Date(), kind: .file, text: paths.joined(separator: "\n"), files: paths, signature: "f:" + Self.hash(Data(paths.joined(separator: "\n").utf8)))
        } else if hasPromisedFiles,
                  let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver], !receivers.isEmpty {
            capturePromisedFiles(receivers, types: typeSet, source: source)
            return nil
        } else if types.contains(.png) || types.contains(.tiff), pasteboard.string(forType: .string) == nil,
                  let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]),
                  png.count <= Self.maxPromisedFileBytes {
            item = ClipItem(id: id, date: Date(), kind: .image, text: "", imageWidth: rep.pixelsWide, imageHeight: rep.pixelsHigh, signature: "i:" + Self.hash(png))
            blobs.append(("image.png", png))
        } else if let string = pasteboard.string(forType: .string), !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let isLink = !trimmed.contains(where: \.isWhitespace) && (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) && URL(string: trimmed) != nil
            var clip = ClipItem(id: id, date: Date(), kind: isLink ? .link : .text, text: string, signature: "t:" + Self.hash(Data(string.utf8)))
            if !isLink, let rtf = pasteboard.data(forType: .rtf), rtf.count < 4_000_000 { clip.hasRTF = true; blobs.append(("content.rtf", rtf)) }
            if !isLink, let html = pasteboard.data(forType: .html), html.count < 4_000_000 { clip.hasHTML = true; blobs.append(("content.html", html)) }
            item = clip
        }
        guard var new = item else { return nil }

        if let index = items.firstIndex(where: { $0.signature == new.signature }) {
            var existing = items.remove(at: index)
            existing.date = Date()
            items.insert(existing, at: 0)
            scheduleSave()
            return existing
        }
        let attribution = Self.sourceAttribution(types: typeSet, source: source)
        new.sourceBundleID = attribution.bundleID
        new.sourceName = attribution.name
        if !blobs.isEmpty {
            try? FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
            for (name, data) in blobs { try? data.write(to: folder(id).appendingPathComponent(name)) }
        }
        items.insert(new, at: 0)
        prune()
        scheduleSave()
        if new.kind == .image { enqueueOCR(new.id) }
        return new
    }

    private static func sourceAttribution(types: Set<NSPasteboard.PasteboardType>, source: NSRunningApplication?) -> (bundleID: String?, name: String?) {
        // Universal Clipboard content comes from another device; the frontmost process (often loginwindow) did not copy it.
        if types.contains(NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")) || source?.bundleIdentifier == "com.apple.loginwindow" {
            return (ClipItem.universalClipboard, ClipItem.universalClipboardName)
        }
        return (source?.bundleIdentifier, source?.localizedName)
    }

    /// Proactively fulfills small image file promises (e.g. from Photos.app) into Sclip's storage.
    /// Videos, RAW photos, archives, packages, large batches, and oversized files are never fetched or stored.
    private func capturePromisedFiles(_ receivers: [NSFilePromiseReceiver], types: Set<NSPasteboard.PasteboardType>, source: NSRunningApplication?) {
        guard receivers.count <= Self.maxPromisedFileCount,
              receivers.allSatisfy(Self.isAllowedPromisedReceiver) else { return }

        let attribution = Self.sourceAttribution(types: types, source: source)
        let captureDate = Date()
        let stagingDir = promiseStagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let queue = promiseQueue

        Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            defer { try? fileManager.removeItem(at: stagingDir) }
            do {
                try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            } catch {
                return
            }

            var receivedURLs: [URL] = []
            var totalBytes = 0

            for (index, receiver) in receivers.enumerated() {
                let slotDir = stagingDir.appendingPathComponent("\(index)", isDirectory: true)
                guard (try? fileManager.createDirectory(at: slotDir, withIntermediateDirectories: true)) != nil else { return }
                let urls = await Self.receivePromise(receiver, into: slotDir, queue: queue)
                guard !urls.isEmpty else { return }
                for url in urls {
                    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]),
                          values.isRegularFile == true,
                          let size = values.fileSize, size > 0,
                          size <= Self.maxPromisedFileBytes else { return }
                    if let actualType = values.contentType, !Self.isAllowedPromisedType(actualType) { return }
                    totalBytes += size
                    guard totalBytes <= Self.maxPromisedTotalBytes else { return }
                    receivedURLs.append(url)
                }
            }

            guard !receivedURLs.isEmpty else { return }

            if receivedURLs.count == 1, let fileURL = receivedURLs.first,
               let pixelSize = Self.imagePixelSize(at: fileURL),
               let contentHash = Self.hashFile(at: fileURL) {
                let signature = "i:" + contentHash
                let fileName = Self.sanitizedFileName(fileURL.lastPathComponent, fallbackExtension: fileURL.pathExtension)
                await MainActor.run {
                    ClipboardStore.shared.commitPromisedImage(from: fileURL, fileName: fileName, width: pixelSize.width, height: pixelSize.height,
                                                              signature: signature, date: captureDate, bundleID: attribution.bundleID, sourceName: attribution.name)
                }
            } else if receivedURLs.count > 1, let combinedHash = Self.hashFiles(receivedURLs) {
                let signature = "pf:" + combinedHash
                let finalURLs = receivedURLs
                await MainActor.run {
                    ClipboardStore.shared.commitPromisedFiles(from: finalURLs, signature: signature, date: captureDate,
                                                              bundleID: attribution.bundleID, sourceName: attribution.name)
                }
            }
        }
    }

    private func commitPromisedImage(from stagedURL: URL, fileName: String, width: Int, height: Int, signature: String, date: Date, bundleID: String?, sourceName: String?) {
        if let index = items.firstIndex(where: { $0.signature == signature }) {
            var existing = items.remove(at: index)
            existing.date = date
            items.insert(existing, at: 0)
            scheduleSave()
            return
        }
        let id = UUID()
        let directory = folder(id)
        let destination = directory.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.moveOrCopy(from: stagedURL, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        var item = ClipItem(id: id, date: date, kind: .image, text: "", imageWidth: width, imageHeight: height, signature: signature)
        item.mediaFile = fileName
        item.sourceBundleID = bundleID
        item.sourceName = sourceName
        items.insert(item, at: 0)
        prune()
        scheduleSave()
        enqueueOCR(id)
    }

    private func commitPromisedFiles(from stagedURLs: [URL], signature: String, date: Date, bundleID: String?, sourceName: String?) {
        if let index = items.firstIndex(where: { $0.signature == signature }) {
            var existing = items.remove(at: index)
            existing.date = date
            items.insert(existing, at: 0)
            scheduleSave()
            return
        }
        let id = UUID()
        let directory = folder(id)
        var storedPaths: [String] = []
        var usedNames: Set<String> = []
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for stagedURL in stagedURLs {
                let baseName = Self.sanitizedFileName(stagedURL.lastPathComponent, fallbackExtension: stagedURL.pathExtension)
                let uniqueName = Self.uniqueFileName(baseName, existing: &usedNames)
                let destination = directory.appendingPathComponent(uniqueName)
                try Self.moveOrCopy(from: stagedURL, to: destination)
                storedPaths.append(destination.path)
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        var item = ClipItem(id: id, date: date, kind: .file, text: storedPaths.joined(separator: "\n"), files: storedPaths, signature: signature)
        item.sourceBundleID = bundleID
        item.sourceName = sourceName
        items.insert(item, at: 0)
        prune()
        scheduleSave()
    }

    private nonisolated static func isAllowedPromisedReceiver(_ receiver: NSFilePromiseReceiver) -> Bool {
        let types: [UTType]
        if !receiver.fileTypes.isEmpty {
            types = receiver.fileTypes.compactMap { UTType($0) }
        } else if !receiver.fileNames.isEmpty {
            types = receiver.fileNames.compactMap { name -> UTType? in
                let ext = (name as NSString).pathExtension
                return ext.isEmpty ? nil : UTType(filenameExtension: ext)
            }
        } else {
            return false
        }
        guard !types.isEmpty else { return false }
        if types.contains(where: isDisallowedPromisedType) { return false }
        return types.contains(where: isAllowedPromisedType)
    }

    private nonisolated static func isDisallowedPromisedType(_ type: UTType) -> Bool {
        type.conforms(to: .rawImage) || type.conforms(to: .audiovisualContent) || type.conforms(to: .movie)
            || type.conforms(to: .video) || type.conforms(to: .audio) || type.conforms(to: .package)
            || type.conforms(to: .folder) || type.conforms(to: .directory) || type.conforms(to: .archive)
            || type.conforms(to: .diskImage) || type.conforms(to: .application) || type.conforms(to: .executable)
    }

    private nonisolated static func isAllowedPromisedType(_ type: UTType) -> Bool {
        type.conforms(to: .image) && !isDisallowedPromisedType(type)
    }

    private nonisolated static func receivePromise(_ receiver: NSFilePromiseReceiver, into directory: URL, queue: OperationQueue) async -> [URL] {
        let expected = max(1, receiver.fileNames.count)
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var collected: [URL] = []
            var finished = false

            func finish(_ result: [URL]) {
                lock.lock()
                guard !finished else { lock.unlock(); return }
                finished = true
                lock.unlock()
                continuation.resume(returning: result)
            }

            let timeoutTask = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: Self.promisedReceiveTimeoutNanoseconds)
                finish([])
            }

            receiver.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: queue) { fileURL, error in
                if error != nil {
                    timeoutTask.cancel()
                    finish([])
                    return
                }
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                collected.append(fileURL)
                let done = collected.count >= expected
                let snapshot = collected
                lock.unlock()
                if done {
                    timeoutTask.cancel()
                    finish(snapshot)
                }
            }
        }
    }

    private nonisolated static func moveOrCopy(from source: URL, to destination: URL) throws {
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    private nonisolated static func imagePixelSize(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        if let orientation = properties[kCGImagePropertyOrientation] as? UInt32, (5...8).contains(orientation) {
            return (height, width)
        }
        return (width, height)
    }

    private nonisolated static func sanitizedFileName(_ raw: String, fallbackExtension: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return fallbackExtension.isEmpty ? "image" : "image.\(fallbackExtension)"
        }
        return cleaned
    }

    private nonisolated static func uniqueFileName(_ name: String, existing: inout Set<String>) -> String {
        if existing.insert(name).inserted { return name }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var suffix = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(suffix)" : "\(stem) \(suffix).\(ext)"
            if existing.insert(candidate).inserted { return candidate }
            suffix += 1
        }
    }

    private nonisolated static func hashFile(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 65_536)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func hashFiles(_ urls: [URL]) -> String? {
        var hasher = SHA256()
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let fileHash = hashFile(at: url) else { return nil }
            hasher.update(data: Data((fileHash + "\n").utf8))
        }
        return hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The link cleaner rewrote the clipboard text; update the entry so the rewrite is not stored twice.
    func replaceText(of id: UUID, with text: String) {
        let signature = "t:" + Self.hash(Data(text.utf8))
        if let duplicate = items.firstIndex(where: { $0.signature == signature && $0.id != id }) {
            removeFiles(items[duplicate].id)
            items.remove(at: duplicate)
        }
        guard let index2 = items.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        items[index2].text = text
        items[index2].signature = signature
        items[index2].kind = (!trimmed.contains(where: \.isWhitespace) && trimmed.hasPrefix("http")) ? .link : .text
        items[index2].hasRTF = false
        items[index2].hasHTML = false
        try? FileManager.default.removeItem(at: folder(id).appendingPathComponent("content.rtf"))
        try? FileManager.default.removeItem(at: folder(id).appendingPathComponent("content.html"))
        scheduleSave()
    }

    // MARK: Management

    /// Deletes whatever is over a limit. Favorites are never deleted and do not count towards any limit.
    func prune() {
        let preferences = Preferences.shared
        let cutoff = preferences.historyDays > 0 ? Date().addingTimeInterval(-Double(preferences.historyDays) * 86400) : .distantPast
        var expired: Set<UUID> = []
        var unpinned = 0
        // Clipboard entries: too old or beyond the count, whichever comes first.
        for item in items where !item.pinned && !item.isArchive {
            if item.date < cutoff || unpinned >= max(10, preferences.historyLimit) { expired.insert(item.id) } else { unpinned += 1 }
        }
        expired.formUnion(overflow(.translation, maxCount: preferences.translationLimit))
        expired.formUnion(overflow(.capture, maxCount: preferences.captureLimit, maxBytes: preferences.captureSizeLimitMB * 1_000_000))
        guard !expired.isEmpty else { return }
        expired.forEach(removeFiles)
        items.removeAll { expired.contains($0.id) }
        scheduleSave()
    }

    /// Records over a limit: past the count the oldest go first, then past the size the largest go first.
    private func overflow(_ kind: ClipItem.Kind, maxCount: Int, maxBytes: Int = 0) -> [UUID] {
        var records = items.filter { $0.kind == kind && !$0.pinned }.sorted { $0.date > $1.date }
        var removed: [UUID] = []
        if maxCount > 0, records.count > maxCount {
            removed = records[maxCount...].map(\.id)
            records.removeLast(records.count - maxCount)
        }
        if maxBytes > 0 {
            var total = records.reduce(0) { $0 + byteCount($1.id) }
            for item in records.sorted(by: { byteCount($0.id) > byteCount($1.id) }) where total > maxBytes {
                total -= byteCount(item.id)
                removed.append(item.id)
            }
        }
        return removed
    }

    /// Size on disk of everything stored for an item.
    func byteCount(_ id: UUID) -> Int {
        if let cached = byteCounts[id] { return cached }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        byteCounts[id] = total
        return total
    }

    func delete(_ item: ClipItem) {
        items.removeAll { $0.id == item.id }
        removeFiles(item.id)
        scheduleSave()
    }

    /// Removes everything except favorites.
    func clearUnpinned() {
        for item in items where !item.pinned && !item.isArchive { removeFiles(item.id) }
        items.removeAll { !$0.pinned && !$0.isArchive }
        scheduleSave()
    }

    /// Removes every screenshot / recording, or every translation.
    func clearArchive(_ kind: ClipItem.Kind, keepingFavorites: Bool = false) {
        let removed = Set(items.filter { $0.kind == kind && !(keepingFavorites && $0.pinned) }.map(\.id))
        removed.forEach(removeFiles)
        items.removeAll { removed.contains($0.id) }
        scheduleSave()
    }

    // MARK: Screenshots, recordings and translations

    /// Keeps a capture whose floating card was closed. Recordings keep their final file (GIF when recorded as GIF).
    func archive(_ capture: CaptureItem) async {
        let id = UUID()
        let directory = folder(id)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let poster = capture.image.pngData() else { return }
            try poster.write(to: directory.appendingPathComponent("image.png"))
            var item = ClipItem(id: id, date: Date(), kind: .capture, text: "", imageWidth: capture.image.width, imageHeight: capture.image.height,
                                signature: "c:" + id.uuidString)
            item.sourceBundleID = Bundle.main.bundleIdentifier
            item.sourceName = capture.kind == .video ? "屏幕录制" : "屏幕截图"
            if capture.kind == .video {
                let file = try await capture.readyFile()
                let name = capture.fileName
                try FileManager.default.copyItem(at: file, to: directory.appendingPathComponent(name))
                item.mediaFile = name
                item.isVideo = true
                item.duration = capture.duration
            } else {
                item.mediaFile = "image.png"
            }
            items.insert(item, at: 0)
            scheduleSave()
            if !item.isRecording { enqueueOCR(id) }
            prune()
        } catch {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Records a translation result; the same text in the same languages updates one entry.
    func recordTranslation(query: String, languages: String, provider: String, text: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return }
        let signature = "tr:" + Self.hash(Data((languages + "\u{0}" + trimmed).utf8))
        var item: ClipItem
        if let index = items.firstIndex(where: { $0.signature == signature }) {
            item = items.remove(at: index)
        } else {
            item = ClipItem(id: UUID(), date: Date(), kind: .translation, text: trimmed, signature: signature)
            item.sourceBundleID = Bundle.main.bundleIdentifier
            item.sourceName = "翻译"
            item.languages = languages
        }
        item.date = Date()
        var results = item.translations ?? []
        if let existing = results.firstIndex(where: { $0.provider == provider }) { results[existing].text = text } else { results.append(ClipItem.Translation(provider: provider, text: text)) }
        item.translations = results
        items.insert(item, at: 0)
        prune()
        scheduleSave()
    }

    func toggleFavorite(_ item: ClipItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].pinned.toggle()
        scheduleSave()
    }

    private func removeFiles(_ id: UUID) {
        thumbnails[id] = nil
        byteCounts[id] = nil
        try? FileManager.default.removeItem(at: folder(id))
    }

    func thumbnail(for item: ClipItem) -> NSImage? {
        if let cached = thumbnails[item.id] { return cached }
        let url = item.kind == .image ? mediaURL(item) : imageURL(item.id)
        guard item.kind == .image || item.kind == .capture, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 480, kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let thumbnail = NSImage(cgImage: image, size: .zero)
        thumbnails[item.id] = thumbnail
        return thumbnail
    }

    // MARK: Writing back

    func write(_ item: ClipItem, plainText: Bool = false, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        switch item.kind {
        case .file:
            pasteboard.writeObjects(item.fileURLs as [NSURL])
        case .capture where item.isRecording:
            pasteboard.writeObjects([mediaURL(item) as NSURL])
        case .translation:
            pasteboard.setString(item.bestTranslation ?? item.text, forType: .string)
        case .image, .capture:
            let entry = NSPasteboardItem()
            let url = item.kind == .image ? mediaURL(item) : imageURL(item.id)
            if let data = try? Data(contentsOf: url) {
                if url.pathExtension.lowercased() == "png" {
                    entry.setData(data, forType: .png)
                    if let tiff = NSImage(data: data)?.tiffRepresentation { entry.setData(tiff, forType: .tiff) }
                } else if let image = NSImage(data: data), let tiff = image.tiffRepresentation {
                    if let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                        entry.setData(png, forType: .png)
                    }
                    entry.setData(tiff, forType: .tiff)
                }
            }
            if item.kind == .image, item.mediaFile != nil, FileManager.default.fileExists(atPath: url.path) {
                entry.setString(url.absoluteString, forType: .fileURL)
            }
            pasteboard.writeObjects([entry])
        case .text, .link:
            let entry = NSPasteboardItem()
            entry.setString(item.text, forType: .string)
            if !plainText {
                if item.hasRTF, let rtf = try? Data(contentsOf: folder(item.id).appendingPathComponent("content.rtf")) { entry.setData(rtf, forType: .rtf) }
                if item.hasHTML, let html = try? Data(contentsOf: folder(item.id).appendingPathComponent("content.html")) { entry.setData(html, forType: .html) }
                if item.kind == .link { entry.setString(item.text.trimmingCharacters(in: .whitespacesAndNewlines), forType: .URL) }
            }
            pasteboard.writeObjects([entry])
        }
        if pasteboard === NSPasteboard.general {
            ClipboardMonitor.shared.syncChangeCount()
            if !item.isArchive, let index = items.firstIndex(where: { $0.id == item.id }) {
                var moved = items.remove(at: index)
                moved.date = Date()
                items.insert(moved, at: 0)
                scheduleSave()
            }
        }
    }

    /// Something NSItemProvider can drag out of the panel.
    func itemProvider(for item: ClipItem) -> NSItemProvider {
        switch item.kind {
        case .file:
            return NSItemProvider(contentsOf: item.fileURLs.first) ?? NSItemProvider()
        case .image:
            return NSItemProvider(contentsOf: mediaURL(item)) ?? NSItemProvider()
        case .capture:
            return NSItemProvider(contentsOf: mediaURL(item)) ?? NSItemProvider()
        case .translation:
            return NSItemProvider(object: (item.bestTranslation ?? item.text) as NSString)
        case .link:
            if let url = item.url { return NSItemProvider(object: url as NSURL) }
            return NSItemProvider(object: item.text as NSString)
        case .text:
            return NSItemProvider(object: item.text as NSString)
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Polls the pasteboard change count (the only public signal macOS offers) and feeds the store and link cleaner.
@MainActor
final class ClipboardMonitor {
    static let shared = ClipboardMonitor()
    private let pasteboard = NSPasteboard.general
    private var timer: Timer?
    private var lastChange: Int
    private let cleaner = LinkCleaner()
    private var cleanTask: Task<Void, Never>?
    private static let skippedTypes: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
                                                    "com.agilebits.onepassword", "de.petermaurer.TransientPasteboardType"]

    init() { lastChange = NSPasteboard.general.changeCount }

    func start() {
        guard timer == nil else { return }
        lastChange = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func syncChangeCount() {
        lastChange = pasteboard.changeCount
    }

    private func tick() {
        let change = pasteboard.changeCount
        guard change != lastChange else { return }
        lastChange = change
        let preferences = Preferences.shared
        let types = Set((pasteboard.types ?? []).map(\.rawValue))
        guard types.isDisjoint(with: Self.skippedTypes) else { return }
        let source = NSWorkspace.shared.frontmostApplication

        var recorded: ClipItem?
        if preferences.clipboardEnabled { recorded = ClipboardStore.shared.capture(pasteboard, source: source) }

        // Link cleaning: silent, never prompts, and never overwrites a newer copy.
        guard preferences.linkCleanerEnabled, types.contains(NSPasteboard.PasteboardType.string.rawValue),
              !types.contains(NSPasteboard.PasteboardType.fileURL.rawValue),
              let text = pasteboard.string(forType: .string), text.count < 20_000,
              text.range(of: "http", options: .caseInsensitive) != nil || text.contains(".") else { return }
        cleanTask?.cancel()
        let parameters = preferences.trackingParameters
        cleanTask = Task { [weak self] in
            guard let self else { return }
            guard let cleaned = await self.cleaner.clean(text, trackingParameters: parameters), cleaned != text,
                  !Task.isCancelled, self.pasteboard.changeCount == change else { return }
            self.pasteboard.clearContents()
            self.pasteboard.setString(cleaned, forType: .string)
            self.lastChange = self.pasteboard.changeCount
            if let recorded { ClipboardStore.shared.replaceText(of: recorded.id, with: cleaned) }
        }
    }
}
