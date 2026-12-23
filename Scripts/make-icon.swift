import AppKit

// Generates Sclip.iconset: a pure white squircle with a blue viewfinder.
let root = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let side = CGFloat(pixels)
        let tileRect = NSRect(x: side * 0.1, y: side * 0.1, width: side * 0.8, height: side * 0.8)
        let tile = NSBezierPath(roundedRect: tileRect, xRadius: side * 0.18, yRadius: side * 0.18)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = side * 0.03
        shadow.shadowOffset = NSSize(width: 0, height: -side * 0.012)
        shadow.set()
        NSColor.white.setFill()
        tile.fill()
        NSShadow().set()
        // Hairline edge so the white tile still reads on white backgrounds.
        NSColor.black.withAlphaComponent(0.08).setStroke()
        tile.lineWidth = max(1, side * 0.004)
        tile.stroke()
        let config = NSImage.SymbolConfiguration(pointSize: side * 0.42, weight: .semibold).applying(.init(paletteColors: [NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)]))
        if let symbol = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let s = symbol.size
            symbol.draw(in: NSRect(x: (side - s.width) / 2, y: (side - s.height) / 2, width: s.width, height: s.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
