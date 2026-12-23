import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import WebKit

struct LensUploadPayload: Identifiable {
    let id = UUID()
    let html: String
    let baseURL: URL
    let thumbnail: NSImage
    let pixelSize: CGSize
}

enum LensService {
    /// Mobile Safari UA so Google Lens serves a compact vertical sheet suited for a floating panel.
    static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    static let baseURL = URL(string: "https://www.google.com/")!

    /// Hides Google's top header / search chrome so the Lens results feel native inside the floating panel.
    static let declutterScriptSource = """
    (function () {
      if (!/(^|\\.)google\\./.test(location.hostname) || location.pathname !== '/search') { return; }
      if (document.getElementById('sclip-lens-declutter')) { return; }
      var style = document.createElement('style');
      style.id = 'sclip-lens-declutter';
      style.textContent = 'body > header, #tsf, #sfcnt { display: none !important; }'
        + ' body { margin-top: 0 !important; padding-top: 0 !important; }';
      document.documentElement.appendChild(style);
      var observer = new MutationObserver(function () {
        if (!document.getElementById('sclip-lens-declutter')) {
          document.documentElement.appendChild(style);
        }
      });
      observer.observe(document.documentElement, { childList: true, subtree: false });
    })();
    """

    static func makeDeclutterScript() -> WKUserScript {
        WKUserScript(source: declutterScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    /// Downscales `image` if needed, encodes it as JPEG, and builds a self-submitting multipart HTML form for Google Lens.
    static func makeUploadPayload(for image: CGImage, viewport: CGSize = CGSize(width: 440, height: 680)) -> LensUploadPayload? {
        let prepared = downscaled(image, maxDimension: 1600) ?? image
        guard let jpeg = jpegData(from: prepared, quality: 0.85) else { return nil }
        let pixelSize = CGSize(width: prepared.width, height: prepared.height)
        let actionURL = uploadURL(viewport: viewport)
        let html = buildUploadHTML(actionURL: actionURL, jpegBase64: jpeg.base64EncodedString(), pixelSize: pixelSize)
        let thumb = NSImage(cgImage: prepared, size: .zero)
        return LensUploadPayload(html: html, baseURL: baseURL, thumbnail: thumb, pixelSize: pixelSize)
    }

    static func uploadURL(viewport: CGSize) -> URL {
        var components = URLComponents(string: "https://lens.google.com/v3/upload")!
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let language = preferredLanguageCode()
        components.queryItems = [
            URLQueryItem(name: "hl", value: language),
            URLQueryItem(name: "st", value: String(timestamp)),
            URLQueryItem(name: "vpw", value: String(Int(viewport.width.rounded()))),
            URLQueryItem(name: "vph", value: String(Int(viewport.height.rounded()))),
            URLQueryItem(name: "ep", value: "ccm")
        ]
        return components.url!
    }

    /// True once Google Lens has redirected the uploaded image to a /search result page carrying a `vsrid` session token.
    static func isLensResultURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(),
              (host == "google.com" || host.hasSuffix(".google.com") || host.contains(".google.")),
              components.path == "/search",
              let items = components.queryItems else { return false }
        return items.contains { $0.name == "vsrid" && !($0.value ?? "").isEmpty }
    }

    /// Builds a Google Lens Multisearch URL by attaching supplementary query text (`q`) to the current Lens session URL.
    static func multisearchURL(from baseURL: URL, text: String, aiMode: Bool = false) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              isLensResultURL(baseURL) else { return nil }
        var items = (components.queryItems ?? []).filter { $0.name != "q" && (!aiMode || $0.name != "udm") }
        items.append(URLQueryItem(name: "q", value: trimmed))
        if aiMode {
            items.append(URLQueryItem(name: "udm", value: "50"))
        }
        components.queryItems = items
        return components.url
    }

    private static func preferredLanguageCode() -> String {
        guard let first = Locale.preferredLanguages.first else { return "zh-CN" }
        if first.hasPrefix("zh-Hans") { return "zh-CN" }
        if first.hasPrefix("zh-Hant") { return "zh-TW" }
        return first
    }

    private static func buildUploadHTML(actionURL: URL, jpegBase64: String, pixelSize: CGSize) -> String {
        let escapedAction = actionURL.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        let dimensions = "\(Int(pixelSize.width)),\(Int(pixelSize.height))"
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <style>html,body{background:transparent}</style></head><body>
        <form id="f" action="\(escapedAction)" method="post" enctype="multipart/form-data">
          <input type="file" name="encoded_image" id="fi" style="display:none">
          <input type="hidden" name="processed_image_dimensions" value="\(dimensions)">
        </form>
        <script>
          (function() {
            var b64 = '\(jpegBase64)';
            var bin = atob(b64);
            var bytes = new Uint8Array(bin.length);
            for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            var file = new File([bytes], 'image.jpg', {type: 'image/jpeg'});
            var dt = new DataTransfer();
            dt.items.add(file);
            document.getElementById('fi').files = dt.files;
            document.getElementById('f').submit();
          })();
        </script>
        </body></html>
        """
    }

    private static func downscaled(_ image: CGImage, maxDimension: CGFloat) -> CGImage? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let longest = max(width, height)
        guard longest > maxDimension else { return image }
        let ratio = maxDimension / longest
        let targetW = max(1, Int((width * ratio).rounded()))
        let targetH = max(1, Int((height * ratio).rounded()))
        guard let context = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return context.makeImage()
    }

    private static func jpegData(from image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
