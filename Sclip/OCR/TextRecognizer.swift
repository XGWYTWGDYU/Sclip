import CoreGraphics
import Foundation
import ImageIO
import Vision

struct OCRText {
    let text: String
    let engine: String
}

/// Offline text recognition: PP-OCRv5 on the bundled ONNX Runtime, with Apple's Vision as a fallback
/// if the model cannot load or fails on an image.
enum TextRecognizer {
    static func recognize(_ data: Data) async throws -> OCRText {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw AppError.message("无法读取图片。") }
        return try await recognize(image)
    }

    static func recognize(_ image: CGImage) async throws -> OCRText {
        let result: OCRText = try await Task.detached(priority: .userInitiated) {
            if let engine = PPOCR.shared, let text = try? engine.recognize(image) {
                return OCRText(text: text.trimmingCharacters(in: .whitespacesAndNewlines), engine: "PP-OCRv5")
            }
            return OCRText(text: try vision(image), engine: "Vision")
        }.value
        guard !result.text.isEmpty else { throw AppError.message("未识别到文字，请重新截图。") }
        return result
    }

    /// Loads the model ahead of the first screenshot, so the first recognition is not slowed by it.
    static func warmUp() {
        Task.detached(priority: .utility) { _ = PPOCR.shared }
    }

    private static func vision(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
