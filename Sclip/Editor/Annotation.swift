import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

enum EditorTool: String, CaseIterable, Identifiable {
    case select, crop, rectangle, ellipse, filledEllipse, line, arrow, text, pixelate, eraseText, spotlight
    var id: String { rawValue }
    var title: String {
        switch self {
        case .select: return "选择 (V)"
        case .crop: return "裁剪 (C)"
        case .rectangle: return "方框 (R)"
        case .ellipse: return "圆圈 (O)"
        case .filledEllipse: return "实心圆 (F)"
        case .line: return "直线 (L)"
        case .arrow: return "箭头 (A)"
        case .text: return "文字 (T)"
        case .pixelate: return "马赛克 (M)"
        case .eraseText: return "消除 (E)"
        case .spotlight: return "聚光灯 (S)"
        }
    }
    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .crop: return "crop"
        case .rectangle: return "square"
        case .ellipse: return "circle"
        case .filledEllipse: return "circle.fill"
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.right"
        case .text: return "t.square"
        case .pixelate: return "checkerboard.rectangle"
        case .eraseText: return "eraser"
        case .spotlight: return "flashlight.on.fill"
        }
    }
    var key: String {
        switch self {
        case .select: return "v"
        case .crop: return "c"
        case .rectangle: return "r"
        case .ellipse: return "o"
        case .filledEllipse: return "f"
        case .line: return "l"
        case .arrow: return "a"
        case .text: return "t"
        case .pixelate: return "m"
        case .eraseText: return "e"
        case .spotlight: return "s"
        }
    }
    var kind: Annotation.Kind? {
        switch self {
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        case .filledEllipse: return .filledEllipse
        case .line: return .line
        case .arrow: return .arrow
        case .text: return .text
        case .pixelate: return .pixelate
        case .eraseText: return .erase
        case .spotlight: return .spotlight
        default: return nil
        }
    }
}

/// Geometry is in image pixels with a bottom-left origin, matching Core Graphics.
struct Annotation: Identifiable, Equatable {
    enum Kind { case rectangle, ellipse, filledEllipse, line, arrow, text, pixelate, spotlight, image, erase }
    var id = UUID()
    var kind: Kind
    var start: CGPoint
    var end: CGPoint
    var color: NSColor
    var width: CGFloat
    var text = ""
    var fontSize: CGFloat = 24
    /// A picture dragged into the editor, or the cleaned-up patch of a text eraser.
    var image: CGImage?

    var isLinear: Bool { kind == .line || kind == .arrow }
    var rect: CGRect {
        if kind == .text {
            let size = textSize
            return CGRect(x: start.x, y: start.y - size.height, width: size.width, height: size.height)
        }
        return CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
    }
    var textAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: fontSize, weight: .bold), .foregroundColor: color]
    }
    var textSize: CGSize {
        let string = text.isEmpty ? " " : text
        let size = (string as NSString).boundingRect(with: CGSize(width: 100_000, height: 100_000), options: [.usesLineFragmentOrigin], attributes: textAttributes).size
        return CGSize(width: ceil(size.width) + 4, height: ceil(size.height))
    }

    /// Hit test with a tolerance in image pixels.
    func contains(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        switch kind {
        case .line, .arrow:
            return Self.distance(point, start, end) <= max(tolerance, width)
        case .rectangle, .ellipse:
            let outer = rect.insetBy(dx: -tolerance, dy: -tolerance)
            let inner = rect.insetBy(dx: tolerance + width, dy: tolerance + width)
            return outer.contains(point) && (inner.isEmpty || !inner.contains(point))
        default:
            return rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
    }

    static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        guard length > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// Resize handles: two endpoints for lines, four corners otherwise.
    var handles: [CGPoint] {
        if isLinear { return [start, end] }
        if kind == .text || kind == .erase { return [] }
        let r = rect
        return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
    }

    mutating func moveHandle(_ index: Int, to point: CGPoint) {
        if isLinear { if index == 0 { start = point } else { end = point }; return }
        let r = rect
        var minX = r.minX, minY = r.minY, maxX = r.maxX, maxY = r.maxY
        switch index {
        case 0: minX = point.x; minY = point.y
        case 1: maxX = point.x; minY = point.y
        case 2: maxX = point.x; maxY = point.y
        default: minX = point.x; maxY = point.y
        }
        start = CGPoint(x: min(minX, maxX), y: min(minY, maxY))
        end = CGPoint(x: max(minX, maxX), y: max(minY, maxY))
    }

    /// Corner radius of a rectangle outline; plain rectangles slightly soften their corners.
    func cornerRadius(scale: CGFloat) -> CGFloat {
        let r = rect
        return max(0, min(width * 1.2, r.width / 2, r.height / 2))
    }

    mutating func offset(by delta: CGPoint) {
        start.x += delta.x; start.y += delta.y
        end.x += delta.x; end.y += delta.y
    }
}

/// Draws annotations in image pixel space. Shared by the live canvas and the final export.
struct AnnotationRenderer {
    let base: CGImage
    let pixelated: CGImage?
    let scale: CGFloat

    static func pixelate(_ image: CGImage, scale: CGFloat) -> CGImage? {
        let input = CIImage(cgImage: image)
        let filter = CIFilter.pixellate()
        filter.inputImage = input.clampedToExtent()
        filter.scale = Float(max(8, 11 * scale))
        filter.center = .zero
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(output, from: input.extent)
    }

    /// `canvas` is the visible paper, which can be larger than the image after extending the crop.
    func draw(_ annotations: [Annotation], in context: CGContext, skipping hidden: UUID? = nil, canvas: CGRect? = nil) {
        let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let paper = canvas ?? bounds
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(base, in: bounds)

        for item in annotations where item.kind == .pixelate && item.id != hidden {
            guard let pixelated else { continue }
            context.saveGState()
            context.clip(to: item.rect.intersection(bounds))
            context.interpolationQuality = .none
            context.draw(pixelated, in: bounds)
            context.restoreGState()
        }

        // Erased text: patches painted from the surrounding background, under everything drawn on top.
        for item in annotations where item.kind == .erase && item.id != hidden {
            if let patch = item.image {
                context.saveGState()
                context.interpolationQuality = .none
                context.draw(patch, in: item.rect)
                context.restoreGState()
            } else {
                // Still being dragged or analysed.
                context.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor)
                context.fill(item.rect)
            }
        }

        let spots = annotations.filter { $0.kind == .spotlight }
        if !spots.isEmpty {
            let path = CGMutablePath()
            path.addRect(paper)
            for spot in spots {
                let radius = min(14 * scale, min(spot.rect.width, spot.rect.height) / 2)
                path.addRoundedRect(in: spot.rect, cornerWidth: radius, cornerHeight: radius)
            }
            context.saveGState()
            context.addPath(path)
            context.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
            context.fillPath(using: .evenOdd)
            context.restoreGState()
        }

        for item in annotations where item.id != hidden {
            switch item.kind {
            case .pixelate, .spotlight, .erase: continue
            default: drawShape(item, in: context)
            }
        }
        context.restoreGState()
    }

    private func drawShape(_ item: Annotation, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(item.color.cgColor)
        context.setFillColor(item.color.cgColor)
        context.setLineWidth(item.width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        let rect = item.rect
        switch item.kind {
        case .rectangle:
            let radius = item.cornerRadius(scale: scale)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.strokePath()
        case .ellipse:
            context.strokeEllipse(in: rect)
        case .filledEllipse:
            context.fillEllipse(in: rect)
        case .line:
            context.move(to: item.start)
            context.addLine(to: item.end)
            context.strokePath()
        case .arrow:
            drawArrow(item, in: context)
        case .image:
            if let image = item.image {
                context.interpolationQuality = .high
                context.draw(image, in: rect)
            }
        case .text:
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            (item.text as NSString).draw(with: CGRect(x: rect.minX + 2, y: rect.minY, width: rect.width, height: rect.height),
                                         options: [.usesLineFragmentOrigin], attributes: item.textAttributes)
            NSGraphicsContext.restoreGraphicsState()
        default: break
        }
        context.restoreGState()
    }

    private func drawArrow(_ item: Annotation, in context: CGContext) {
        guard let path = Self.arrowPath(item, scale: scale) else { return }
        context.addPath(path)
        context.setLineWidth(max(1, item.width * 0.3))
        context.drawPath(using: .fillStroke)
    }

    /// Tapered arrow: a shaft that widens toward a solid head.
    static func arrowPath(_ item: Annotation, scale: CGFloat) -> CGPath? {
        let dx = item.end.x - item.start.x, dy = item.end.y - item.start.y
        let length = hypot(dx, dy)
        guard length > 1 else { return nil }
        let ux = dx / length, uy = dy / length
        let px = -uy, py = ux
        let head = min(length * 0.6, max(item.width * 4.2, 16 * scale))
        let headWidth = head * 0.62
        let base = CGPoint(x: item.end.x - ux * head, y: item.end.y - uy * head)
        let tail = item.width * 0.25, neck = item.width * 0.75
        let path = CGMutablePath()
        path.move(to: CGPoint(x: item.start.x + px * tail, y: item.start.y + py * tail))
        path.addLine(to: CGPoint(x: base.x + px * neck, y: base.y + py * neck))
        path.addLine(to: CGPoint(x: base.x + px * headWidth, y: base.y + py * headWidth))
        path.addLine(to: item.end)
        path.addLine(to: CGPoint(x: base.x - px * headWidth, y: base.y - py * headWidth))
        path.addLine(to: CGPoint(x: base.x - px * neck, y: base.y - py * neck))
        path.addLine(to: CGPoint(x: item.start.x - px * tail, y: item.start.y - py * tail))
        path.closeSubpath()
        return path
    }

    func export(_ annotations: [Annotation], crop: CGRect) -> CGImage? {
        let rect = crop.integral
        guard rect.width >= 1, rect.height >= 1,
              let context = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: (base.colorSpace?.model == .rgb ? base.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: -rect.minX, y: -rect.minY)
        // Area added by extending the crop past the image is white; the image keeps its own transparency.
        let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        if !bounds.contains(rect) {
            let extra = CGMutablePath()
            extra.addRect(rect)
            extra.addRect(bounds)
            context.addPath(extra)
            context.setFillColor(CGColor.white)
            context.fillPath(using: .evenOdd)
        }
        draw(annotations, in: context, canvas: rect)
        return context.makeImage()
    }
}
