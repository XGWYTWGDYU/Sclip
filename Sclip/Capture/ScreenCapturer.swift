import AppKit
import ScreenCaptureKit

/// On-screen window as reported by the window server, front to back.
struct WindowInfo: Equatable {
    enum Kind: Equatable { case normal, popover, menubar, dock }
    let id: CGWindowID
    let frame: CGRect        // AppKit global coordinates
    let pid: pid_t
    let owner: String
    let title: String
    var kind: Kind = .normal
    /// Menu bar and Dock: special system surfaces captured via dedicated ScreenCaptureKit filters.
    var isSystem: Bool { kind == .menubar || kind == .dock }
}

enum ScreenCapturer {
    static func ensurePermission() throws {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw AppError.message("请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中允许 Sclip，然后重新打开 Sclip。")
        }
    }

    static func content() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    /// Sclip's own windows that are content, not capture UI: editors, settings, translation, pinned images, the clipboard
    /// history and the open shelf.
    @MainActor
    static var ownContentWindowIDs: Set<CGWindowID> {
        Set(NSApp.windows.filter { window in
            window.isVisible && (window === ClipboardPanelController.shared.window || window === NotchShelfController.shared.expandedWindow || window is TranslationPanel || window is PinnedImageWindow || window is LensPanel || (!(window is NSPanel) && !(window is OverlayWindow) && window.level == .normal))
        }.map { CGWindowID($0.windowNumber) })
    }

    /// On-screen windows in z-order (frontmost first), excluding Sclip's capture UI.
    /// With `includeSystem`, the menu bar, the Dock and floating panels of other apps are included too.
    @MainActor
    static func windows(includeSystem: Bool = false) -> [WindowInfo] {
        let own = ProcessInfo.processInfo.processIdentifier
        var ownContent = ownContentWindowIDs
        // The shelf's window is much larger than what it draws, so it can't be picked as a window, only as a region.
        if let shelf = NotchShelfController.shared.expandedWindow { ownContent.remove(CGWindowID(shelf.windowNumber)) }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let screens = NSScreen.screens.map(\.frame)
        var addedDock = false
        return list.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  pid != own || ownContent.contains(id),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let title = info[kCGWindowName as String] as? String ?? ""
            let frame = bounds.flippedToAppKit
            if layer != 0 {
                guard includeSystem, layer < Int(CGWindowLevelForKey(.screenSaverWindow)) else { return nil }
                if owner == "Window Server" {
                    guard title == "Menubar", frame.height > 0 else { return nil }
                    return WindowInfo(id: id, frame: frame, pid: pid, owner: "菜单栏", title: "", kind: .menubar)
                }
                if owner == "Dock" {
                    // The Dock's window covers the whole screen; find the visible bar instead.
                    guard !addedDock, let rect = dockFrame() else { return nil }
                    addedDock = true
                    return WindowInfo(id: id, frame: rect, pid: pid, owner: "程序坞", title: "", kind: .dock)
                }
                // Floating panels and menu bar popovers of other apps; skip invisible full-screen overlays.
                guard bounds.width > 8, bounds.height > 8,
                      !screens.contains(where: { abs($0.width - frame.width) < 2 && abs($0.height - frame.height) < 2 }) else { return nil }
                return WindowInfo(id: id, frame: frame, pid: pid, owner: owner, title: title, kind: .popover)
            }
            guard bounds.width > 40, bounds.height > 30, owner != "Window Server", owner != "Dock" else { return nil }
            return WindowInfo(id: id, frame: frame, pid: pid, owner: owner, title: title, kind: .normal)
        }
    }

    /// The visible Dock bar in AppKit coordinates: exact through Accessibility, otherwise the strip
    /// the Dock reserves at the screen edge. Nil while the Dock is hidden.
    static func dockFrame() -> CGRect? {
        if AXIsProcessTrusted(), let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            let app = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.2)
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &children) == .success, let elements = children as? [AXUIElement] {
                for element in elements {
                    var role: CFTypeRef?
                    AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
                    guard (role as? String) == kAXListRole as String else { continue }
                    var positionValue: CFTypeRef?, sizeValue: CFTypeRef?
                    var position = CGPoint.zero, size = CGSize.zero
                    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
                          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
                          let positionValue, let sizeValue,
                          AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
                          AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { continue }
                    let rect = CGRect(origin: position, size: size).flippedToAppKit
                    guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) else { continue }
                    // Only when the Dock is actually on screen (not auto-hidden off the edge).
                    let visible = rect.intersection(screen.frame)
                    guard visible.width > rect.width * 0.8, visible.height > rect.height * 0.8 else { return nil }
                    return visible.integral
                }
            }
        }
        for screen in NSScreen.screens {
            let full = screen.frame, visible = screen.visibleFrame
            if visible.minY - full.minY > 4 { return CGRect(x: full.minX, y: full.minY, width: full.width, height: visible.minY - full.minY) }
            if visible.minX - full.minX > 4 { return CGRect(x: full.minX, y: full.minY, width: visible.minX - full.minX, height: full.height) }
            if full.maxX - visible.maxX > 4 { return CGRect(x: visible.maxX, y: full.minY, width: full.maxX - visible.maxX, height: full.height) }
        }
        return nil
    }

    /// The frontmost window of the active application, falling back to the topmost normal window.
    /// What "capture the front window" should take: the sheet open on the focused window when there is one
    /// (it is the front-most thing the user is looking at), otherwise the window itself.
    enum FrontTarget {
        case window(WindowInfo)
        /// A sheet with a window of its own, attached to `parent`.
        case sheet(WindowInfo, parent: WindowInfo)
        /// A sheet drawn inside its window: cut out of the window's capture. `rect` is in AppKit global coordinates.
        case part(of: WindowInfo, rect: CGRect)
    }

    @MainActor
    static func frontTarget() -> FrontTarget? {
        guard let window = frontWindow() else { return nil }
        let list = windows()
        // The app's front-most window is usually the sheet itself.
        if let parent = sheetParent(of: window, in: list) { return .sheet(window, parent: parent) }
        guard AXIsProcessTrusted(), let sheet = focusedSheetFrame(pid: window.pid) else { return .window(window) }
        let near: (CGRect, CGRect) -> Bool = { a, b in
            abs(a.minX - b.minX) < 3 && abs(a.minY - b.minY) < 3 && abs(a.width - b.width) < 3 && abs(a.height - b.height) < 3
        }
        if let own = list.first(where: { $0.pid == window.pid && near($0.frame, sheet) }) {
            let parent = sheetParent(of: own, in: list) ?? list.first { $0.pid == own.pid && $0.id != own.id && $0.frame.contains(own.frame) }
            return parent.map { .sheet(own, parent: $0) } ?? .window(own)
        }
        // Otherwise the sheet lives inside the window's own view tree (SwiftUI sheets): cut it out.
        let parent = windows().first { $0.pid == window.pid && $0.frame.contains(CGPoint(x: sheet.midX, y: sheet.midY)) } ?? window
        return .part(of: parent, rect: sheet.intersection(parent.frame))
    }

    /// The frame (AppKit global coordinates) of a sheet attached to the app's focused window, through Accessibility.
    private static func focusedSheetFrame(pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focusedWindow = focused, CFGetTypeID(focusedWindow) == AXUIElementGetTypeID() else { return nil }
        let element = focusedWindow as! AXUIElement
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
              let list = children as? [AXUIElement] else { return nil }
        for child in list.reversed() {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role)
            guard (role as? String) == kAXSheetRole as String, let frame = axFrame(child), frame.width > 20, frame.height > 20 else { continue }
            return frame
        }
        return nil
    }

    private static func axFrame(_ element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?, sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(positionValue as! AXValue, .cgPoint, &position)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        // Accessibility uses top-left screen coordinates, like Core Graphics window bounds.
        return CGRect(origin: position, size: size).flippedToAppKit
    }

    @MainActor
    static func frontWindow() -> WindowInfo? {
        let all = windows()
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, let match = all.first(where: { $0.pid == pid }) { return match }
        return all.first
    }

    static func captureWindow(_ id: CGWindowID, shadow: Bool) async throws -> CGImage {
        try ensurePermission()
        let content = try await content()
        guard let window = content.windows.first(where: { $0.windowID == id }) else { throw AppError.message("找不到这个窗口，它可能已经关闭。") }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.ignoreShadowsSingleWindow = !shadow
        configuration.shouldBeOpaque = false
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.backgroundColor = CGColor.clear
        configuration.includeChildWindows = true
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int((filter.contentRect.width * scale).rounded())
        configuration.height = Int((filter.contentRect.height * scale).rounded())
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return shadow ? balancedShadow(image) ?? image : image
    }

    /// Captures the Menubar and all status-bar icons cleanly without any app windows underneath.
    @MainActor
    static func captureMenubar(frame: CGRect, on screen: NSScreen) async throws -> CGImage {
        try ensurePermission()
        let content = try await content()
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            throw AppError.message("找不到这块屏幕。")
        }
        let menubarWindows = content.windows.filter { $0.windowLayer == 24 || $0.windowLayer == 25 }
        let filter = SCContentFilter(display: display, including: menubarWindows)
        let scale = CGFloat(filter.pointPixelScale)
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        let topLeftRect = CGRect(x: frame.minX, y: primaryMaxY - frame.maxY, width: frame.width, height: frame.height)
        let localRect = topLeftRect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = localRect
        configuration.width = max(1, Int((localRect.width * scale).rounded()))
        configuration.height = max(1, Int((localRect.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.shouldBeOpaque = false
        configuration.backgroundColor = CGColor.clear
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    /// Captures the Dock with its live on-screen composited backdrop masked to the Dock's isolated window silhouette.
    /// `desktopIndependentWindow` alone renders glass over transparent black (making Light Mode popovers unreadable),
    /// so we take the live composited on-screen pixels and mask them with the isolated window's exact silhouette & shadow.
    @MainActor
    static func captureVibrantWindow(_ id: CGWindowID, shadow: Bool, trimTransparent: Bool = false) async throws -> CGImage {
        try ensurePermission()
        let content = try await content()
        guard let scWindow = content.windows.first(where: { $0.windowID == id }) else {
            throw AppError.message("找不到这个窗口，它可能已经关闭。")
        }
        guard let display = content.displays.first(where: { $0.frame.intersects(scWindow.frame) }) ?? content.displays.first else {
            return try await captureWindow(id, shadow: shadow)
        }

        // 1. Isolated silhouette (no shadow) to know exact rounded-corner interior vs transparent exterior.
        let maskFilter = SCContentFilter(desktopIndependentWindow: scWindow)
        let scale = CGFloat(maskFilter.pointPixelScale)
        let maskConfig = SCStreamConfiguration()
        maskConfig.ignoreShadowsSingleWindow = true
        maskConfig.shouldBeOpaque = false
        maskConfig.showsCursor = false
        maskConfig.captureResolution = .best
        maskConfig.pixelFormat = kCVPixelFormatType_32BGRA
        maskConfig.colorSpaceName = CGColorSpace.sRGB
        maskConfig.backgroundColor = CGColor.clear
        maskConfig.includeChildWindows = true
        maskConfig.width = max(1, Int((maskFilter.contentRect.width * scale).rounded()))
        maskConfig.height = max(1, Int((maskFilter.contentRect.height * scale).rounded()))
        let maskImage = try await SCScreenshotManager.captureImage(contentFilter: maskFilter, configuration: maskConfig)

        // 2. Live on-screen composited pixels of the exact window frame (preserves real Liquid Glass / vibrancy).
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let keep = ownContentWindowIDs
        let liveFilter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: content.windows.filter { keep.contains($0.windowID) })
        let localRect = scWindow.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let liveConfig = SCStreamConfiguration()
        liveConfig.sourceRect = localRect
        liveConfig.width = maskImage.width
        liveConfig.height = maskImage.height
        liveConfig.showsCursor = false
        liveConfig.captureResolution = .best
        liveConfig.pixelFormat = kCVPixelFormatType_32BGRA
        liveConfig.colorSpaceName = CGColorSpace.sRGB
        let liveImage = try await SCScreenshotManager.captureImage(contentFilter: liveFilter, configuration: liveConfig)

        // 3. Mask live vibrant pixels with the isolated window's silhouette (boosts partial glass alpha to full body opacity while preserving anti-aliased rounded corners).
        guard let maskedBody = compositeVibrantBody(live: liveImage, silhouette: maskImage) else {
            return maskImage
        }

        if trimTransparent {
            return trimTransparentBounds(maskedBody) ?? maskedBody
        }

        guard shadow else { return maskedBody }

        // 4. Composite authentic window shadow underneath the vibrant body.
        let shadowFilter = SCContentFilter(desktopIndependentWindow: scWindow)
        let shadowConfig = SCStreamConfiguration()
        shadowConfig.ignoreShadowsSingleWindow = false
        shadowConfig.shouldBeOpaque = false
        shadowConfig.showsCursor = false
        shadowConfig.captureResolution = .best
        shadowConfig.pixelFormat = kCVPixelFormatType_32BGRA
        shadowConfig.colorSpaceName = CGColorSpace.sRGB
        shadowConfig.backgroundColor = CGColor.clear
        shadowConfig.includeChildWindows = true
        shadowConfig.width = max(1, Int((shadowFilter.contentRect.width * scale).rounded()))
        shadowConfig.height = max(1, Int((shadowFilter.contentRect.height * scale).rounded()))
        guard let shadowImage = try? await SCScreenshotManager.captureImage(contentFilter: shadowFilter, configuration: shadowConfig),
              let ctx = CGContext(data: nil, width: shadowImage.width, height: shadowImage.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return maskedBody
        }
        ctx.draw(shadowImage, in: CGRect(x: 0, y: 0, width: shadowImage.width, height: shadowImage.height))
        let offsetX = (scWindow.frame.minX - shadowFilter.contentRect.minX) * scale
        let offsetY = (shadowFilter.contentRect.maxY - scWindow.frame.maxY) * scale
        ctx.draw(maskedBody, in: CGRect(x: offsetX, y: offsetY, width: CGFloat(maskedBody.width), height: CGFloat(maskedBody.height)))
        let combined = ctx.makeImage() ?? maskedBody
        return balancedShadow(combined) ?? combined
    }

    /// Applies the isolated window's rounded-corner silhouette to the live vibrant screenshot:
    /// pixels with silhouette alpha == 0 become transparent; interior glass pixels (even low alpha) become opaque live pixels.
    private static func compositeVibrantBody(live: CGImage, silhouette: CGImage) -> CGImage? {
        let w = live.width, h = live.height
        guard silhouette.width == w, silhouette.height == h, w > 0, h > 0 else { return nil }
        var livePixels = [UInt8](repeating: 0, count: w * h * 4)
        var maskPixels = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue

        let ok1 = livePixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return false }
            ctx.draw(live, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        let ok2 = maskPixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return false }
            ctx.draw(silhouette, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok1, ok2 else { return nil }

        // Find a representative interior alpha (translucent glass popovers may have body alpha ~60-180 instead of 255).
        var maxAlpha: UInt8 = 0
        for i in stride(from: 3, to: w * h * 4, by: 4) {
            if maskPixels[i] > maxAlpha { maxAlpha = maskPixels[i] }
        }
        // Normalize edge transition smoothly up to `threshold` so interior glass becomes fully opaque while anti-aliased corners stay smooth.
        let threshold = max(16.0, min(96.0, Double(maxAlpha) * 0.65))
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let ma = maskPixels[i + 3]
            if ma <= 2 {
                livePixels[i] = 0; livePixels[i + 1] = 0; livePixels[i + 2] = 0; livePixels[i + 3] = 0
            } else if Double(ma) < threshold {
                let factor = Double(ma) / threshold
                livePixels[i] = UInt8(Double(livePixels[i]) * factor)
                livePixels[i + 1] = UInt8(Double(livePixels[i + 1]) * factor)
                livePixels[i + 2] = UInt8(Double(livePixels[i + 2]) * factor)
                livePixels[i + 3] = UInt8(255.0 * factor)
            } else {
                livePixels[i + 3] = 255
            }
        }
        return livePixels.withUnsafeMutableBytes { buf in
            CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info)?.makeImage()
        }
    }

    private static func trimTransparentBounds(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 4, h > 4 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            for x in 0..<w where pixels[(y * w + x) * 4 + 3] > 4 {
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return image.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
    }

    /// The capture frame can include uneven empty space beside the shadow. Trim to the visible pixels, then give the
    /// window equal margins left and right (the shadow is naturally deeper below, so top and bottom stay as drawn).
    static func balancedShadow(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 4, height > 4 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // Visible extent (any shadow) and the window body (opaque), per column and row.
        var visible = (minX: width, maxX: -1, minY: height, maxY: -1)
        var body = (minX: width, maxX: -1)
        for y in 0..<height {
            for x in 0..<width {
                let alpha = pixels[(y * width + x) * 4 + 3]
                if alpha > 3 {
                    visible.minX = min(visible.minX, x); visible.maxX = max(visible.maxX, x)
                    visible.minY = min(visible.minY, y); visible.maxY = max(visible.maxY, y)
                }
                if alpha > 250 { body.minX = min(body.minX, x); body.maxX = max(body.maxX, x) }
            }
        }
        guard visible.maxX >= visible.minX, body.maxX > body.minX else { return nil }
        let margin = min(body.minX - visible.minX, visible.maxX - body.maxX)
        let left = body.minX - margin, right = body.maxX + margin
        // Rows are top-first in the bitmap, as in CGImage cropping.
        return image.cropping(to: CGRect(x: left, y: visible.minY, width: right - left + 1, height: visible.maxY - visible.minY + 1))
    }

    /// Captures a whole display at native resolution, without Sclip's own windows.
    @MainActor
    static func captureDisplay(_ screen: NSScreen, content provided: SCShareableContent? = nil) async throws -> CGImage {
        try ensurePermission()
        let content: SCShareableContent
        if let provided { content = provided } else { content = try await Self.content() }
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { throw AppError.message("找不到这块屏幕。") }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        // Sclip's capture UI is left out, but its editors, settings, translation panel and pinned images are content.
        let keep = ownContentWindowIDs
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: content.windows.filter { keep.contains($0.windowID) })
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int((filter.contentRect.width * scale).rounded())
        configuration.height = Int((filter.contentRect.height * scale).rounded())
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.colorSpaceName = CGColorSpace.sRGB
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    /// Crops a rectangle (AppKit global coordinates) out of an image of `screen`.
    static func crop(_ image: CGImage, screen: NSScreen, rect: CGRect) -> CGImage? {
        let scale = CGFloat(image.width) / screen.frame.width
        let local = rect.intersection(screen.frame)
        guard !local.isNull, local.width >= 1, local.height >= 1 else { return nil }
        let pixels = CGRect(x: (local.minX - screen.frame.minX) * scale, y: (screen.frame.maxY - local.maxY) * scale,
                            width: local.width * scale, height: local.height * scale).integral
        return image.cropping(to: pixels)
    }

    static func captureRect(_ rect: CGRect) async throws -> CGImage {
        guard let screen = NSScreen.screens.max(by: { $0.frame.intersection(rect).area < $1.frame.intersection(rect).area }) else { throw AppError.message("没有可用屏幕。") }
        let image = try await captureDisplay(screen)
        guard let cropped = crop(image, screen: screen, rect: rect) else { throw AppError.message("选区无效。") }
        return cropped
    }
}

extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

extension CGImage {
    func pngData() -> Data? {
        let rep = NSBitmapImageRep(cgImage: self)
        return rep.representation(using: .png, properties: [:])
    }
    func jpegData(quality: CGFloat = 0.9) -> Data? {
        NSBitmapImageRep(cgImage: self).representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
