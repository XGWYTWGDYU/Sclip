import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// One screenshot or recording waiting in the floating stack.
@MainActor
final class CaptureItem: ObservableObject, Identifiable {
    enum Kind { case image, video }
    let id = UUID()
    let kind: Kind
    let date = Date()
    @Published var image: CGImage { didSet { cachedFile = nil; preview = NSImage(cgImage: image, size: .zero); cardPreview = Self.flattened(image) } }
    @Published private(set) var preview: NSImage
    /// The picture for the floating card: transparent areas (window captures) filled with the card's light gray,
    /// so the hover blur, which treats the picture as opaque, never shows them as black.
    @Published private(set) var cardPreview: NSImage
    /// Pixels per point of the source display; keeps pinned windows and the editor at true size.
    let scale: CGFloat
    private(set) var videoURL: URL?
    var duration: TimeInterval = 0
    private var cachedFile: URL?
    /// Recordings made in GIF format: kept as video for editing, handed out as GIF.
    var exportsGIF = false
    private var gifURL: URL?
    private var gifTask: Task<Void, Never>?

    init(image: CGImage, scale: CGFloat) {
        kind = .image
        self.image = image
        self.scale = max(1, scale)
        videoURL = nil
        preview = NSImage(cgImage: image, size: .zero)
        cardPreview = Self.flattened(image)
    }

    init(video: URL, poster: CGImage, duration: TimeInterval, scale: CGFloat) {
        kind = .video
        image = poster
        self.scale = max(1, scale)
        videoURL = video
        self.duration = duration
        preview = NSImage(cgImage: poster, size: .zero)
        cardPreview = Self.flattened(poster)
    }

    static func flattened(_ image: CGImage) -> NSImage {
        let opaque: [CGImageAlphaInfo] = [.none, .noneSkipFirst, .noneSkipLast]
        guard !opaque.contains(image.alphaInfo) else { return NSImage(cgImage: image, size: .zero) }
        // Small is enough for a 200-point card.
        let scale = min(1, 800 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return NSImage(cgImage: image, size: .zero)
        }
        context.setFillColor(CGColor(gray: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage().map { NSImage(cgImage: $0, size: .zero) } ?? NSImage(cgImage: image, size: .zero)
    }

    var pointSize: NSSize { NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale) }
    var fileName: String {
        let ext = kind == .video ? (exportsGIF ? "gif" : (videoURL?.pathExtension ?? "mp4")) : "png"
        return FileNamer.name(prefix: kind == .video ? "Sclip 录屏" : "Sclip", ext: ext, date: date)
    }

    /// Builds the GIF in the background; until it is ready the video file stands in.
    func prepareGIF() {
        guard exportsGIF, let videoURL else { return }
        gifTask?.cancel()
        let destination = videoURL.deletingPathExtension().appendingPathExtension("gif")
        gifURL = nil
        gifTask = Task { @MainActor in
            do {
                try await GIFEncoder.convert(videoURL, to: destination)
                guard !Task.isCancelled else { return }
                self.gifURL = destination
            } catch { Toast.shared.error("GIF 生成失败：\(error.localizedDescription)") }
        }
    }

    /// Waits for the GIF when the user saves or copies before it is ready.
    func readyFile() async throws -> URL {
        if exportsGIF { await gifTask?.value }
        return try file()
    }

    /// A real file for drag and drop and pasting into apps that only accept files.
    func file() throws -> URL {
        if exportsGIF, let gifURL, FileManager.default.fileExists(atPath: gifURL.path) { return gifURL }
        if let videoURL { return videoURL }
        if let cachedFile, FileManager.default.fileExists(atPath: cachedFile.path) { return cachedFile }
        let folder = AppPaths.current.captures.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName)
        guard let data = image.pngData() else { throw AppError.message("无法编码 PNG。") }
        try data.write(to: url, options: .atomic)
        cachedFile = url
        return url
    }

    func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        switch kind {
        case .image:
            let item = NSPasteboardItem()
            if let png = image.pngData() { item.setData(png, forType: .png) }
            if let tiff = preview.tiffRepresentation { item.setData(tiff, forType: .tiff) }
            pasteboard.writeObjects([item])
        case .video:
            if let url = try? file() { pasteboard.writeObjects([url as NSURL]) }
        }
    }

    @discardableResult
    func save(to destinationFolder: URL? = nil) throws -> URL {
        let folder = destinationFolder ?? Preferences.shared.saveFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = FileNamer.unique(folder, fileName)
        if videoURL != nil { try FileManager.default.copyItem(at: try file(), to: destination) }
        else {
            guard let data = image.pngData() else { throw AppError.message("无法编码 PNG。") }
            try data.write(to: destination, options: .atomic)
        }
        return destination
    }

    func discardFiles() {
        try? FileManager.default.removeItem(at: AppPaths.current.captures.appendingPathComponent(id.uuidString, isDirectory: true))
        if let videoURL { try? FileManager.default.removeItem(at: videoURL) }
        if let gifURL { try? FileManager.default.removeItem(at: gifURL) }
    }

    /// The video editor exported a new cut; swap it in and drop the old file.
    func replaceVideo(with url: URL) async {
        guard kind == .video, let (poster, length) = await Self.poster(for: url) else { return }
        if let old = videoURL, old != url { try? FileManager.default.removeItem(at: old) }
        videoURL = url
        duration = length
        image = poster
        prepareGIF()
    }

    static func poster(for url: URL) async -> (CGImage, TimeInterval)? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1200, height: 1200)
        let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        guard let image = try? await generator.image(at: CMTime(seconds: min(0.5, duration / 2), preferredTimescale: 600)).image else { return nil }
        return (image, duration)
    }
}
