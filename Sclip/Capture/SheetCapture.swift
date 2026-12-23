import AppKit
import ScreenCaptureKit

/// Sheets (the cards System Settings and many apps slide over a window) are windows of their own, but the window
/// server draws them as part of their parent: capturing a sheet's window ID returns the whole parent window, and
/// even a display capture limited to the sheet shows the parent through its rounded corners. So a sheet is
/// captured from its spot on screen, and the parent's pixels in the corners are made transparent by comparing
/// with a capture of the parent alone (which leaves its sheets out).
extension ScreenCapturer {
    /// The window `window` is a sheet of, if it is one: the app's next window behind it, which holds it centred
    /// horizontally. `list` is front to back, as `windows()` returns it.
    static func sheetParent(of window: WindowInfo, in list: [WindowInfo]) -> WindowInfo? {
        guard !window.isSystem, let index = list.firstIndex(where: { $0.id == window.id }),
              let parent = list[(index + 1)...].first(where: { $0.pid == window.pid && !$0.isSystem }) else { return nil }
        let frame = window.frame, outer = parent.frame
        guard outer.insetBy(dx: -1, dy: -1).contains(frame), frame.width < outer.width - 4 || frame.height < outer.height - 4,
              abs(outer.midX - frame.midX) < 2 else { return nil }
        return parent
    }

    static func captureSheet(_ sheet: WindowInfo, parent: WindowInfo) async throws -> CGImage {
        try ensurePermission()
        let content = try await content()
        guard let sheetWindow = content.windows.first(where: { $0.windowID == sheet.id }) else { throw AppError.message("找不到这个窗口，它可能已经关闭。") }
        let frame = sheetWindow.frame        // top-left global coordinates, like display frames
        guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }) ?? content.displays.first
        else { throw AppError.message("找不到这块屏幕。") }

        let filter = SCContentFilter(display: display, including: [sheetWindow])
        let scale = CGFloat(filter.pointPixelScale)
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.width = Int((frame.width * scale).rounded())
        configuration.height = Int((frame.height * scale).rounded())
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.shouldBeOpaque = false
        configuration.backgroundColor = CGColor.clear
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)

        guard let parentWindow = content.windows.first(where: { $0.windowID == parent.id }) else { return image }
        let parentFilter = SCContentFilter(desktopIndependentWindow: parentWindow)
        let parentConfiguration = SCStreamConfiguration()
        parentConfiguration.includeChildWindows = false
        parentConfiguration.ignoreShadowsSingleWindow = true
        parentConfiguration.showsCursor = false
        parentConfiguration.captureResolution = .best
        parentConfiguration.pixelFormat = kCVPixelFormatType_32BGRA
        parentConfiguration.colorSpaceName = CGColorSpace.sRGB
        parentConfiguration.width = Int((parentFilter.contentRect.width * scale).rounded())
        parentConfiguration.height = Int((parentFilter.contentRect.height * scale).rounded())
        guard let parentImage = try? await SCScreenshotManager.captureImage(contentFilter: parentFilter, configuration: parentConfiguration) else { return image }
        let behind = CGRect(x: (frame.minX - parentFilter.contentRect.minX) * scale, y: (frame.minY - parentFilter.contentRect.minY) * scale,
                            width: CGFloat(image.width), height: CGFloat(image.height)).integral
        guard let parentPart = parentImage.cropping(to: behind), parentPart.width == image.width, parentPart.height == image.height else { return image }
        return clearCorners(image, behind: parentPart, scale: scale) ?? image
    }

    /// Makes the parent showing through a sheet's rounded corners transparent: flood-fills from each corner
    /// over pixels that match the parent, then gives the anti-aliased edge a matching partial alpha.
    private static func clearCorners(_ image: CGImage, behind: CGImage, scale: CGFloat) -> CGImage? {
        let width = image.width, height = image.height
        guard var sheet = RGBA(image), let parent = RGBA(behind) else { return nil }
        let reach = Int(min(48 * scale, CGFloat(min(width, height)) / 2))
        guard reach > 1 else { return nil }
        var cleared = [Bool](repeating: false, count: width * height)
        let corners = [(0, 0, 1, 1), (width - 1, 0, -1, 1), (0, height - 1, 1, -1), (width - 1, height - 1, -1, -1)]
        for (cx, cy, sx, sy) in corners {
            func inBox(_ x: Int, _ y: Int) -> Bool { abs(x - cx) < reach && abs(y - cy) < reach }
            var stack = [(cx, cy)]
            while let (x, y) = stack.popLast() {
                guard x >= 0, x < width, y >= 0, y < height, inBox(x, y), !cleared[y * width + x],
                      RGBA.distance(sheet.color(x, y), parent.color(x, y)) <= 6 else { continue }
                cleared[y * width + x] = true
                stack.append(contentsOf: [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)])
            }
        }
        // The edge: pixels next to the cleared area, or on the outermost rows and columns of a corner (macOS corners
        // run into the straight edges gradually), are a blend of the parent and the sheet. Give them partial alpha.
        let original = sheet
        for (cx, cy, sx, sy) in corners {
            for y in max(0, cy - reach + 1)...min(height - 1, cy + reach - 1) {
                for x in max(0, cx - reach + 1)...min(width - 1, cx + reach - 1) where !cleared[y * width + x] {
                    var near = min(x, y, width - 1 - x, height - 1 - y) <= 1
                    if !near {
                        for dy in -2...2 where !near { for dx in -2...2 {
                            let nx = x + dx, ny = y + dy
                            if nx >= 0, nx < width, ny >= 0, ny < height, cleared[ny * width + nx] { near = true; break }
                        } }
                    }
                    guard near else { continue }
                    let ix = min(width - 1, max(0, x + 3 * sx)), iy = min(height - 1, max(0, y + 3 * sy))
                    let s = original.color(x, y), p = parent.color(x, y), inner = original.color(ix, iy)
                    let span = RGBA.distance(inner, p)
                    guard span > 12 else { continue }
                    let alpha = min(1, Double(RGBA.distance(s, p)) / Double(span))
                    guard alpha < 0.98 else { continue }
                    sheet.set(x, y, (Int(Double(inner.r) * alpha), Int(Double(inner.g) * alpha), Int(Double(inner.b) * alpha), Int(Double(inner.a) * alpha)))
                }
            }
        }
        for index in 0..<(width * height) where cleared[index] { sheet.pixels.replaceSubrange(index * 4..<index * 4 + 4, with: [0, 0, 0, 0]) }
        return sheet.image()
    }

    /// Premultiplied RGBA pixels, top row first.
    private struct RGBA {
        let width: Int, height: Int
        var pixels: [UInt8]
        typealias Color = (r: Int, g: Int, b: Int, a: Int)

        init?(_ image: CGImage) {
            width = image.width; height = image.height
            pixels = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
        }
        func color(_ x: Int, _ y: Int) -> Color {
            let i = (y * width + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]), Int(pixels[i + 3]))
        }
        mutating func set(_ x: Int, _ y: Int, _ c: Color) {
            let i = (y * width + x) * 4
            pixels[i] = UInt8(clamping: c.r); pixels[i + 1] = UInt8(clamping: c.g); pixels[i + 2] = UInt8(clamping: c.b); pixels[i + 3] = UInt8(clamping: c.a)
        }
        static func distance(_ a: Color, _ b: Color) -> Int { max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b), abs(a.a - b.a)) }
        func image() -> CGImage? {
            var copy = pixels
            return copy.withUnsafeMutableBytes { buffer in
                CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
            }
        }
    }
}
