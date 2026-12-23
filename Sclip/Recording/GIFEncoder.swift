import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Turns a recording into an endlessly looping GIF.
enum GIFEncoder {
    static func convert(_ video: URL, to destination: URL, fps: Double = 15, maxWidth: CGFloat = 960) async throws {
        let asset = AVURLAsset(url: video)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        guard duration > 0 else { throw AppError.message("录屏是空的。") }
        let count = max(1, Int(duration * fps))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxWidth, height: maxWidth * 4)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let times = (0..<count).map { CMTime(seconds: Double($0) / fps, preferredTimescale: 600) }

        try? FileManager.default.removeItem(at: destination)
        guard let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw AppError.message("无法创建 GIF 文件。")
        }
        CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frame = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps, kCGImagePropertyGIFUnclampedDelayTime: 1 / fps]] as CFDictionary
        // The file must get exactly `count` frames: a frame that cannot be decoded repeats its neighbour.
        var written = 0, pending = 0
        var last: CGImage?
        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            guard let image = try? result.image else {
                if let last { CGImageDestinationAddImage(output, last, frame); written += 1 } else { pending += 1 }
                continue
            }
            for _ in 0...pending { CGImageDestinationAddImage(output, image, frame); written += 1 }
            pending = 0
            last = image
        }
        guard let last else { throw AppError.message("GIF 编码失败。") }
        while written < count { CGImageDestinationAddImage(output, last, frame); written += 1 }
        guard CGImageDestinationFinalize(output) else { throw AppError.message("GIF 编码失败。") }
    }
}
