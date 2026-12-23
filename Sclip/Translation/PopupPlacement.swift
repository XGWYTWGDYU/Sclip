import AppKit

enum PopupPlacement {
    static func frame(size: NSSize, anchor: NSPoint?, current: NSRect, visibleFrame bounds: NSRect) -> NSRect {
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        // Opens at the mouse, like the floating clipboard panel: the top-left corner just above and left of the pointer.
        // Without an anchor (moved by hand, or growing with its content) the top edge stays where it is.
        let proposed = anchor.map { NSPoint(x: $0.x - 24, y: $0.y + 24 - height) }
            ?? NSPoint(x: current.minX, y: current.maxY - height)
        return NSRect(x: max(bounds.minX, min(proposed.x, bounds.maxX - width)),
                      y: max(bounds.minY, min(proposed.y, bounds.maxY - height)),
                      width: width, height: height)
    }
}
