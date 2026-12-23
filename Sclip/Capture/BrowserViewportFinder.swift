import AppKit
import ApplicationServices

/// Discovers the visible webpage viewport rectangles (`AXWebArea`) inside open browser windows
/// via the macOS Accessibility API — no browser extension or process injection required.
enum BrowserViewportFinder {
    private static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "company.thebrowser.Browser",
        "com.vivaldi.Vivaldi"
    ]

    private static let safariBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview"
    ]

    private static let supportedBundleIDs = chromiumBundleIDs.union(safariBundleIDs)

    /// Container roles worth descending into during fallback search (skips AXToolbar and small chrome).
    private static let containerRoles: Set<String> = [
        kAXGroupRole as String,
        kAXSplitGroupRole as String,
        kAXScrollAreaRole as String,
        kAXTabGroupRole as String,
        "AXUnknown"
    ]

    /// Finds visible webpage viewport rects (AppKit global coordinates) keyed by `CGWindowID`.
    /// Runs off the main actor so the capture overlay never blocks.
    static func discover(for windows: [WindowInfo]) async -> [CGWindowID: [CGRect]] {
        guard AXIsProcessTrusted() else { return [:] }
        var byPID: [pid_t: (bundleID: String, windows: [WindowInfo])] = [:]
        for window in windows where window.kind == .normal {
            if let existing = byPID[window.pid] {
                byPID[window.pid] = (existing.bundleID, existing.windows + [window])
            } else if let bundleID = NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier,
                      supportedBundleIDs.contains(bundleID) {
                byPID[window.pid] = (bundleID, [window])
            }
        }
        guard !byPID.isEmpty else { return [:] }

        let targets = byPID
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        return await Task.detached(priority: .userInitiated) {
            var result: [CGWindowID: [CGRect]] = [:]
            for (pid, entry) in targets {
                let isChromium = chromiumBundleIDs.contains(entry.bundleID)
                let found = discoverForProcess(pid: pid, isChromium: isChromium, windows: entry.windows, primaryMaxY: primaryMaxY)
                for (id, rects) in found { result[id] = rects }
            }
            return result
        }.value
    }

    private static func discoverForProcess(pid: pid_t, isChromium: Bool, windows: [WindowInfo], primaryMaxY: CGFloat) -> [CGWindowID: [CGRect]] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.35)

        var found = findViewports(app: app, windows: windows, primaryMaxY: primaryMaxY)

        // Chromium lazy-loads its inner AXWebArea until AXManualAccessibility / AXEnhancedUserInterface is enabled.
        if found.isEmpty && isChromium {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            for _ in 0..<8 {
                Thread.sleep(forTimeInterval: 0.05)
                found = findViewports(app: app, windows: windows, primaryMaxY: primaryMaxY)
                if !found.isEmpty { break }
            }
        }
        return found
    }

    private static func findViewports(app: AXUIElement, windows: [WindowInfo], primaryMaxY: CGFloat) -> [CGWindowID: [CGRect]] {
        var result: [CGWindowID: [CGRect]] = [:]

        // Strategy 1: Focused UI element walk-up (instant O(1) when the browser has a focused page).
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            let focused = focusedRef as! AXUIElement
            for window in windows {
                if let rect = extractWebAreaByWalkingUp(from: focused, windowBounds: window.frame) {
                    result[window.id, default: []].append(rect)
                }
            }
        }

        // Strategy 2: Direct AX hit-test in the lower/middle content area of each browser window, walking UP to AXWebArea.
        for window in windows {
            let rects = probeWebAreas(in: app, window: window, primaryMaxY: primaryMaxY)
            for rect in rects {
                var list = result[window.id] ?? []
                appendUnique(rect, to: &list)
                result[window.id] = list.sorted { $0.area < $1.area }
            }
        }

        // Strategy 3: Pruned container walk over AXWindows (handles partially occluded windows or split panes).
        let remaining = windows.filter { result[$0.id] == nil }
        if !remaining.isEmpty {
            let axWindows = copyWindows(from: app)
            var used = Set<CGWindowID>()
            for axWindow in axWindows {
                guard let axFrame = frame(of: axWindow)?.flippedToAppKit else { continue }
                guard let match = remaining.first(where: { target in
                    !used.contains(target.id) &&
                    abs(target.frame.minX - axFrame.minX) <= 16 &&
                    abs(target.frame.minY - axFrame.minY) <= 16 &&
                    abs(target.frame.width - axFrame.width) <= 16 &&
                    abs(target.frame.height - axFrame.height) <= 16
                }) else { continue }
                used.insert(match.id)
                let rects = walkContainersForWebAreas(in: axWindow, windowBounds: match.frame)
                if !rects.isEmpty { result[match.id] = rects }
            }
        }
        return result
    }

    private static func probeWebAreas(in app: AXUIElement, window: WindowInfo, primaryMaxY: CGFloat) -> [CGRect] {
        let f = window.frame
        guard f.width >= 160, f.height >= 160 else { return [] }
        let probes: [CGPoint] = [
            CGPoint(x: f.midX, y: f.minY + f.height * 0.42),
            CGPoint(x: f.minX + f.width * 0.25, y: f.minY + f.height * 0.42),
            CGPoint(x: f.minX + f.width * 0.78, y: f.minY + f.height * 0.42)
        ]
        var rects: [CGRect] = []
        for appKitPoint in probes {
            let cgX = Float(appKitPoint.x)
            let cgY = Float(primaryMaxY - appKitPoint.y)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, cgX, cgY, &hit) == .success, let hit else { continue }
            if let rect = extractWebAreaByWalkingUp(from: hit, windowBounds: f) {
                appendUnique(rect, to: &rects)
            }
        }
        return rects.sorted { $0.area < $1.area }
    }

    /// Walks UP from any hit DOM node to `AXWebArea` (supports deep modern DOM trees up to 200 levels).
    private static func extractWebAreaByWalkingUp(from start: AXUIElement, windowBounds: CGRect) -> CGRect? {
        var current: AXUIElement? = start
        var webArea: AXUIElement?
        var hops = 0
        while let el = current, hops < 200 {
            hops += 1
            let role = stringAttribute(el, kAXRoleAttribute)
            if role == "AXWebArea" {
                webArea = el
                break
            }
            if role == kAXWindowRole as String || role == kAXApplicationRole as String {
                break
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID() else { break }
            current = (parentRef as! AXUIElement)
        }
        guard let webArea, let rawWebFrame = frame(of: webArea)?.flippedToAppKit else { return nil }

        // Clip against enclosing AXScrollArea / AXGroup containers and windowBounds so full scroll height is clamped to the visible viewport.
        var clip = rawWebFrame.intersection(windowBounds)
        var ancestor: AXUIElement? = webArea
        for _ in 0..<5 {
            var parentRef: CFTypeRef?
            guard let el = ancestor,
                  AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef, CFGetTypeID(parentRef) == AXUIElementGetTypeID() else { break }
            let parent = parentRef as! AXUIElement
            let role = stringAttribute(parent, kAXRoleAttribute) ?? ""
            if role == kAXWindowRole as String || role == kAXApplicationRole as String { break }
            if let pFrame = frame(of: parent)?.flippedToAppKit, pFrame.width >= 120, pFrame.height >= 80 {
                let intersected = clip.intersection(pFrame)
                if !intersected.isNull { clip = intersected }
            }
            ancestor = parent
        }
        let visible = clip.integral
        guard !visible.isNull, visible.width >= 120, visible.height >= 80,
              (visible.width < windowBounds.width - 2 || visible.height < windowBounds.height - 2) else { return nil }
        return visible
    }

    private static func copyWindows(from app: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else { return [] }
        return list
    }

    /// Pruned search over large container elements (skips toolbars and small chrome < 120×80).
    private static func walkContainersForWebAreas(in root: AXUIElement, windowBounds: CGRect) -> [CGRect] {
        var queue: [(element: AXUIElement, clip: CGRect, depth: Int)] = [(root, windowBounds, 0)]
        var head = 0
        var visited = 0
        var rects: [CGRect] = []

        while head < queue.count && visited < 360 {
            let (element, clip, depth) = queue[head]
            head += 1
            visited += 1
            guard depth <= 20 else { continue }

            var childrenValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue) == .success,
                  let children = childrenValue as? [AXUIElement] else { continue }

            for child in children {
                guard let role = stringAttribute(child, kAXRoleAttribute) else { continue }
                if role == "AXWebArea" {
                    if let raw = frame(of: child)?.flippedToAppKit {
                        let visible = raw.intersection(clip).intersection(windowBounds).integral
                        if !visible.isNull, visible.width >= 120, visible.height >= 80,
                           (visible.width < windowBounds.width - 2 || visible.height < windowBounds.height - 2) {
                            appendUnique(visible, to: &rects)
                        }
                    }
                    continue
                }
                guard containerRoles.contains(role) else { continue }
                var nextClip = clip
                if let childFrame = frame(of: child)?.flippedToAppKit {
                    // Tab strips, toolbars, and bookmarks bars are < 80pt tall — skip them immediately.
                    guard childFrame.width >= 120, childFrame.height >= 80 else { continue }
                    let intersected = clip.intersection(childFrame)
                    if !intersected.isNull { nextClip = intersected }
                }
                queue.append((child, nextClip, depth + 1))
            }
        }
        return rects.sorted { $0.area < $1.area }
    }

    private static func appendUnique(_ rect: CGRect, to list: inout [CGRect]) {
        if !list.contains(where: {
            abs($0.minX - rect.minX) <= 2 && abs($0.minY - rect.minY) <= 2 &&
            abs($0.width - rect.width) <= 2 && abs($0.height - rect.height) <= 2
        }) {
            list.append(rect)
        }
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var posValue: CFTypeRef?, sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posValue, let sizeValue else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
