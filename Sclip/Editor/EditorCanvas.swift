import AppKit
import SwiftUI
import Combine

struct EditorCanvasRepresentable: NSViewRepresentable {
    let model: EditorModel
    func makeNSView(context: Context) -> EditorCanvas { EditorCanvas(model: model) }
    func updateNSView(_ view: EditorCanvas, context: Context) {}
}

/// Interactive canvas. Converts between view points and image pixels and handles every drawing tool.
final class EditorCanvas: NSView, NSTextFieldDelegate {
    private let model: EditorModel
    private var observation: AnyCancellable?
    private var drag: Drag?
    private var textField: NSTextField?
    private var editingTextID: UUID?

    private enum Drag {
        case create(UUID, CGPoint)
        case move(UUID, CGPoint, Annotation)
        case handle(UUID, Int)
        case cropNew(CGPoint)
        case cropMove(CGPoint, CGRect)
        case cropHandle(Int, CGRect, CGPoint)
    }

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        observation = model.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async {
                self?.refreshActiveTextField()
                self?.needsDisplay = true
            }
        }
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }

    // MARK: Dropping images

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        NSImage.canInit(with: sender.draggingPasteboard) ? .copy : []
    }

    /// A dropped picture becomes a movable, resizable layer centered where it was dropped.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard model.tool != .crop, let image = NSImage(pasteboard: sender.draggingPasteboard),
              let rep = image.representations.max(by: { $0.pixelsWide < $1.pixelsWide }),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        var size = CGSize(width: max(1, rep.pixelsWide), height: max(1, rep.pixelsHigh))
        if size.width <= 1 { size = CGSize(width: cgImage.width, height: cgImage.height) }
        // At most 60% of the picture being edited, never enlarged.
        let fit = min(1, model.crop.width * 0.6 / size.width, model.crop.height * 0.6 / size.height)
        size = CGSize(width: size.width * fit, height: size.height * fit)
        let center = toImage(convert(sender.draggingLocation, from: nil))
        var item = Annotation(kind: .image, start: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2),
                              end: CGPoint(x: center.x + size.width / 2, y: center.y + size.height / 2), color: .clear, width: 0)
        item.image = cgImage
        model.checkpoint()
        model.annotations.append(item)
        if model.tool.kind != nil { model.tool = .select }
        model.selectedID = item.id
        window?.makeFirstResponder(self)
        return true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }

    // MARK: Geometry

    /// The part shown on screen: the image plus room to extend while cropping, otherwise the crop.
    private var region: CGRect { model.tool == .crop ? model.cropCanvas : model.crop }
    /// The "paper": the image, plus any white area the crop adds around it.
    private var paper: CGRect { model.tool == .crop ? model.pendingCrop.union(model.imageBounds) : model.crop }
    /// Fits the region in the window, never larger than 100%.
    private var fitZoom: CGFloat {
        let padding: CGFloat = 36
        let available = NSSize(width: max(50, bounds.width - padding * 2), height: max(50, bounds.height - padding * 2))
        return min(available.width / region.width, available.height / region.height, 1 / model.scale * 1.0)
    }
    /// Pinch / ⌘+ / ⌘− multiply the fitted size; two-finger scrolling pans while zoomed in.
    private var magnification: CGFloat = 1
    private var pan: CGPoint = .zero
    private var lastTool: EditorTool?
    private var zoom: CGFloat { fitZoom * magnification }
    private var origin: CGPoint {
        CGPoint(x: (bounds.width - region.width * zoom) / 2 + pan.x, y: (bounds.height - region.height * zoom) / 2 + pan.y)
    }
    private func toView(_ p: CGPoint) -> CGPoint { CGPoint(x: origin.x + (p.x - region.minX) * zoom, y: origin.y + (p.y - region.minY) * zoom) }
    private func toImage(_ p: CGPoint) -> CGPoint { CGPoint(x: region.minX + (p.x - origin.x) / zoom, y: region.minY + (p.y - origin.y) / zoom) }
    private func toView(_ r: CGRect) -> CGRect {
        let a = toView(r.origin)
        return CGRect(x: a.x, y: a.y, width: r.width * zoom, height: r.height * zoom)
    }
    private var tolerance: CGFloat { 6 / zoom }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Entering or leaving crop changes what is shown; start again from the fitted view.
        if (model.tool == .crop) != (lastTool == .crop) {
            if lastTool != nil { magnification = 1; pan = .zero; layoutTextField() }
        }
        lastTool = model.tool
        let paperFrame = toView(paper)
        // Soft shadow under the paper; white where the crop extends past the image.
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -6), blur: 24, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(paperFrame)
        context.restoreGState()
        drawCheckerboard(in: toView(model.imageBounds.intersection(paper)), context: context)

        context.saveGState()
        context.clip(to: paperFrame)
        context.translateBy(x: origin.x - region.minX * zoom, y: origin.y - region.minY * zoom)
        context.scaleBy(x: zoom, y: zoom)
        model.renderer.draw(model.annotations, in: context, skipping: editingTextID, canvas: paper)
        context.restoreGState()

        if model.tool == .crop { drawCropOverlay(context) }
        if let selected = model.selected { drawSelection(selected, context) }
    }

    private func drawCheckerboard(in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.clip(to: rect)
        context.setFillColor(NSColor(white: 0.95, alpha: 1).cgColor)
        context.fill(rect)
        context.setFillColor(NSColor(white: 0.86, alpha: 1).cgColor)
        let tile: CGFloat = 8
        var y = rect.minY
        var row = 0
        while y < rect.maxY {
            var x = rect.minX + (row % 2 == 0 ? 0 : tile)
            while x < rect.maxX { context.fill(CGRect(x: x, y: y, width: tile, height: tile)); x += tile * 2 }
            y += tile; row += 1
        }
        context.restoreGState()
    }

    /// The selection outline follows the shape itself; resize handles stay on its bounding box.
    private func drawSelection(_ item: Annotation, _ context: CGContext) {
        var transform = CGAffineTransform(translationX: origin.x - region.minX * zoom, y: origin.y - region.minY * zoom).scaledBy(x: zoom, y: zoom)
        let rect = item.rect
        let gap: CGFloat = 3                       // view points between the shape and the outline
        let shape: CGPath?
        var stroked = item.width * zoom
        switch item.kind {
        case .rectangle:
            let radius = item.cornerRadius(scale: model.scale)
            shape = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: &transform)
        case .ellipse:
            shape = CGPath(ellipseIn: rect, transform: &transform)
        case .filledEllipse:
            shape = CGPath(ellipseIn: rect, transform: &transform); stroked = 0
        case .line:
            let path = CGMutablePath()
            path.move(to: item.start); path.addLine(to: item.end)
            shape = path.copy(using: &transform)
        case .arrow:
            shape = AnnotationRenderer.arrowPath(item, scale: model.scale)?.copy(using: &transform); stroked = max(1, item.width * 0.3) * zoom
        default:
            shape = CGPath(rect: rect, transform: &transform); stroked = 0
        }
        if let shape {
            // The shape grown outward by the gap: its filled area plus a band around its stroke. Only the
            // outer edge of that region is drawn, so the outline is a single line that hugs the form.
            let band = shape.copy(strokingWithWidth: stroked + gap * 2, lineCap: .round, lineJoin: .round, miterLimit: 10)
            let outline = shape.union(band)
            context.saveGState()
            context.addPath(outline)
            context.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor)
            context.setLineWidth(1.5)
            context.strokePath()
            context.restoreGState()
        }
        for handle in item.handles { drawHandle(toView(handle)) }
    }

    private func drawHandle(_ p: CGPoint) {
        let dot = NSBezierPath(ovalIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
        NSColor.white.setFill(); dot.fill()
        NSColor.controlAccentColor.setStroke(); dot.lineWidth = 1.5; dot.stroke()
    }

    private func drawCropOverlay(_ context: CGContext) {
        let imageFrame = toView(paper)
        let cropFrame = toView(model.pendingCrop)
        let dim = NSBezierPath(rect: imageFrame)
        dim.append(NSBezierPath(rect: cropFrame))
        dim.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.5).setFill()
        dim.fill()
        let border = NSBezierPath(rect: cropFrame)
        border.lineWidth = 1.5
        NSColor.white.setStroke()
        border.stroke()
        // Rule-of-thirds guides.
        let guides = NSBezierPath()
        for i in 1...2 {
            let x = cropFrame.minX + cropFrame.width * CGFloat(i) / 3, y = cropFrame.minY + cropFrame.height * CGFloat(i) / 3
            guides.move(to: CGPoint(x: x, y: cropFrame.minY)); guides.line(to: CGPoint(x: x, y: cropFrame.maxY))
            guides.move(to: CGPoint(x: cropFrame.minX, y: y)); guides.line(to: CGPoint(x: cropFrame.maxX, y: y))
        }
        guides.lineWidth = 0.5
        NSColor.white.withAlphaComponent(0.5).setStroke()
        guides.stroke()
        drawCropHandles(context)
        let size = "\(Int(model.pendingCrop.width)) × \(Int(model.pendingCrop.height))"
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white]
        let text = NSAttributedString(string: size, attributes: attributes)
        // Above the (on-screen) top edge, or just inside it when there is no room.
        let anchor = cropHandleFrame
        var box = CGRect(x: anchor.minX, y: anchor.maxY + 8, width: text.size().width + 12, height: text.size().height + 4)
        if box.maxY > bounds.maxY - 4 { box.origin.y = anchor.maxY - box.height - 10; box.origin.x = anchor.minX + 10 }
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
        text.draw(at: CGPoint(x: box.minX + 6, y: box.minY + 2))
    }

    /// The crop's frame in view points, pulled inside the view so its handles stay reachable when zoomed in.
    private var cropHandleFrame: CGRect {
        let frame = toView(model.pendingCrop)
        let visible = bounds.insetBy(dx: 10, dy: 10)
        let clamped = frame.intersection(visible)
        return clamped.isNull || clamped.width < 30 || clamped.height < 30 ? frame : clamped
    }

    /// Handle positions in view points, in the order bottom-left, bottom, bottom-right, right, top-right, top, top-left, left.
    /// Side handles stay on screen; a corner handle exists only while that corner itself is on screen.
    private var cropHandlePoints: [CGPoint?] {
        let real = CaptureOverlayController.handlePoints(toView(model.pendingCrop))
        let visible = bounds.insetBy(dx: 2, dy: 2)
        return CaptureOverlayController.handlePoints(cropHandleFrame).enumerated().map { index, point in
            index % 2 == 0 && !visible.contains(real[index]) ? nil : point
        }
    }

    /// Photos-style handles: thick L-shaped corners and short bars on each side.
    private func drawCropHandles(_ context: CGContext) {
        let frame = cropHandleFrame
        let arm: CGFloat = min(20, frame.width / 3, frame.height / 3), bar: CGFloat = min(30, frame.width / 3, frame.height / 3), thickness: CGFloat = 4
        let path = CGMutablePath()
        let o = thickness / 2 - 0.75                  // sit just outside the white border
        // Corners: (corner point, horizontal direction, vertical direction)
        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: frame.minX - o, y: frame.minY - o), 1, 1), (CGPoint(x: frame.maxX + o, y: frame.minY - o), -1, 1),
            (CGPoint(x: frame.maxX + o, y: frame.maxY + o), -1, -1), (CGPoint(x: frame.minX - o, y: frame.maxY + o), 1, -1),
        ]
        let shown = cropHandlePoints
        for (corner, (p, dx, dy)) in corners.enumerated() where shown[[0, 2, 4, 6][corner]] != nil {
            path.move(to: CGPoint(x: p.x + dx * arm, y: p.y)); path.addLine(to: p); path.addLine(to: CGPoint(x: p.x, y: p.y + dy * arm))
        }
        path.move(to: CGPoint(x: frame.midX - bar / 2, y: frame.minY - o)); path.addLine(to: CGPoint(x: frame.midX + bar / 2, y: frame.minY - o))
        path.move(to: CGPoint(x: frame.midX - bar / 2, y: frame.maxY + o)); path.addLine(to: CGPoint(x: frame.midX + bar / 2, y: frame.maxY + o))
        path.move(to: CGPoint(x: frame.minX - o, y: frame.midY - bar / 2)); path.addLine(to: CGPoint(x: frame.minX - o, y: frame.midY + bar / 2))
        path.move(to: CGPoint(x: frame.maxX + o, y: frame.midY - bar / 2)); path.addLine(to: CGPoint(x: frame.maxX + o, y: frame.midY + bar / 2))
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 2, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        context.addPath(path)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(thickness)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        commitText()
        let viewPoint = convert(event.locationInWindow, from: nil)
        let point = toImage(viewPoint)

        if model.tool == .crop {
            switch target(at: viewPoint, point: point) {
            case .cropHandle(let index): drag = .cropHandle(index, model.pendingCrop, point); cropAtEdge = true; cursor(for: .cropHandle(index)).set()
            case .cropBody: drag = .cropMove(point, model.pendingCrop); NSCursor.closedHand.set()
            default: drag = .cropNew(point)
            }
            return
        }

        switch target(at: viewPoint, point: point) {
        case .handle(let item, let index):
            model.checkpoint()
            drag = .handle(item.id, index)
            cursor(for: .handle(item, index)).set()
            return
        case .body(let item):
            if item.kind == .text && event.clickCount == 2 { beginEditing(item); return }
            // Erased areas belong to their spot in the picture: select (to delete), never drag.
            if item.kind == .erase { model.selectedID = item.id; return }
            model.selectedID = item.id
            model.checkpoint()
            drag = .move(item.id, point, item)
            NSCursor.closedHand.set()
            return
        case .editText(let item):
            model.selectedID = item.id
            beginEditing(item)
            return
        case .create, .none:
            break
        default:
            break
        }
        model.selectedID = nil
        guard let kind = model.tool.kind else { return }
        if kind == .text {
            var text = Annotation(kind: .text, start: point, end: point, color: model.color, width: model.strokeWidth)
            text.fontSize = model.fontSize
            text.start.y += text.textSize.height / 2
            model.checkpoint()
            model.annotations.append(text)
            model.selectedID = text.id
            beginEditing(text)
            return
        }
        let item = Annotation(kind: kind, start: point, end: point, color: model.color, width: model.strokeWidth)
        model.checkpoint()
        model.annotations.append(item)
        drag = .create(item.id, point)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = toImage(convert(event.locationInWindow, from: nil))
        let shift = event.modifierFlags.contains(.shift)
        guard let drag else { return }
        switch drag {
        case .create(let id, let start):
            update(id) { item in
                item.end = shift ? constrained(start, point, linear: item.isLinear) : point
                item.start = start
            }
        case .move(let id, let start, let original):
            update(id) { item in
                item = original
                item.offset(by: CGPoint(x: point.x - start.x, y: point.y - start.y))
            }
        case .handle(let id, let index):
            update(id) { $0.moveHandle(index, to: point) }
            // Keep the resize cursor (its direction follows a line's new angle).
            if let item = model.annotations.first(where: { $0.id == id }) { cursor(for: .handle(item, index)).set() }
        case .cropNew(let start):
            model.pendingCrop = limited(CGRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y)))
        case .cropMove(let start, let original):
            model.pendingCrop = original.offsetBy(dx: point.x - start.x, dy: point.y - start.y)
        case .cropHandle(let index, let original, let start):
            // Moves by the drag distance: a handle pulled in from an off-screen edge must not make that edge jump.
            let dx = point.x - start.x, dy = point.y - start.y
            var minX = original.minX, minY = original.minY, maxX = original.maxX, maxY = original.maxY
            if [0, 6, 7].contains(index) { minX += dx }
            if [2, 3, 4].contains(index) { maxX += dx }
            if [0, 1, 2].contains(index) { minY += dy }
            if [4, 5, 6].contains(index) { maxY += dy }
            // Pulling past the picture's edge first sticks at the edge for a moment, then extends the canvas.
            let image = model.imageBounds
            if [0, 6, 7].contains(index) { minX = detent(minX, edge: image.minX, outward: -1) }
            if [2, 3, 4].contains(index) { maxX = detent(maxX, edge: image.maxX, outward: 1) }
            if [0, 1, 2].contains(index) { minY = detent(minY, edge: image.minY, outward: -1) }
            if [4, 5, 6].contains(index) { maxY = detent(maxY, edge: image.maxY, outward: 1) }
            // A light tick from the trackpad when a dragged edge lands on the picture's edge.
            let atEdge = ([0, 6, 7].contains(index) && minX == image.minX) || ([2, 3, 4].contains(index) && maxX == image.maxX)
                || ([0, 1, 2].contains(index) && minY == image.minY) || ([4, 5, 6].contains(index) && maxY == image.maxY)
            if atEdge && !cropAtEdge { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
            cropAtEdge = atEdge
            model.pendingCrop = limited(CGRect(x: min(minX, maxX), y: min(minY, maxY), width: abs(maxX - minX), height: abs(maxY - minY)))
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { drag = nil; updateCursor(convert(event.locationInWindow, from: nil)) }
        guard let drag else { return }
        switch drag {
        case .create(let id, _):
            if let item = model.annotations.first(where: { $0.id == id }) {
                let tiny = item.isLinear ? hypot(item.end.x - item.start.x, item.end.y - item.start.y) < 4 / zoom : (item.rect.width < 3 / zoom || item.rect.height < 3 / zoom)
                if tiny { model.annotations.removeAll { $0.id == id }; model.discardCheckpoint() }
                else {
                    if !item.isLinear { update(id) { $0.start = item.rect.origin; $0.end = CGPoint(x: item.rect.maxX, y: item.rect.maxY) } }
                    if item.kind != .spotlight { model.selectedID = id }
                    if item.kind == .erase { eraseText(id, in: item.rect) }
                }
            }
        case .move(let id, _, let original):
            if model.annotations.first(where: { $0.id == id }) == original { model.discardCheckpoint() }
        case .cropNew:
            if model.pendingCrop.width < 8 || model.pendingCrop.height < 8 { model.pendingCrop = model.imageBounds }
            model.growCropCanvas()
        case .cropMove, .cropHandle:
            model.growCropCanvas()
        default: break
        }
    }

    private var cropAtEdge = false

    /// A crop edge within the first few points past the picture's edge stays on it; further out it
    /// continues from there, so leaving the edge takes a deliberate pull rather than a jump.
    private func detent(_ value: CGFloat, edge: CGFloat, outward: CGFloat) -> CGFloat {
        let beyond = (value - edge) * outward
        let hold = 18 / zoom
        guard beyond > 0 else { return value }
        return beyond <= hold ? edge : edge + (beyond - hold) * outward
    }

    /// The crop may extend past the image in any direction (the pointer can leave the window while
    /// dragging), up to a size that can still be rendered.
    private func limited(_ rect: CGRect) -> CGRect {
        let side = EditorModel.maxCanvasSide
        return CGRect(x: rect.minX, y: rect.minY, width: min(side, rect.width), height: min(side, rect.height))
    }

    /// Works out the cleaned patch for a text-eraser box in the background, then shows it.
    private func eraseText(_ id: UUID, in rect: CGRect) {
        let base = model.base
        Task { @MainActor in
            guard let (patch, region) = await TextEraser.patch(from: base, rect: rect) else {
                model.annotations.removeAll { $0.id == id }
                if model.selectedID == id { model.selectedID = nil }
                model.discardCheckpoint()
                return
            }
            guard let index = model.annotations.firstIndex(where: { $0.id == id }) else { return }
            model.annotations[index].image = patch
            model.annotations[index].start = region.origin
            model.annotations[index].end = CGPoint(x: region.maxX, y: region.maxY)
        }
    }

    private func update(_ id: UUID, _ change: (inout Annotation) -> Void) {
        guard let index = model.annotations.firstIndex(where: { $0.id == id }) else { return }
        change(&model.annotations[index])
    }

    private func constrained(_ start: CGPoint, _ point: CGPoint, linear: Bool) -> CGPoint {
        let dx = point.x - start.x, dy = point.y - start.y
        if linear {
            let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
            let length = hypot(dx, dy)
            return CGPoint(x: start.x + cos(angle) * length, y: start.y + sin(angle) * length)
        }
        let side = max(abs(dx), abs(dy))
        return CGPoint(x: start.x + (dx < 0 ? -side : side), y: start.y + (dy < 0 ? -side : side))
    }

    // MARK: Hit testing & cursors

    private enum Target {
        case cropHandle(Int), cropBody, handle(Annotation, Int), body(Annotation), editText(Annotation), create, none
    }

    /// One place decides what a click would do, so the cursor always tells the truth.
    /// Drawing tools only grab the selected shape; other shapes are grabbed with the select tool,
    /// so drawing on top of an existing mosaic or box creates new content.
    private func target(at viewPoint: CGPoint, point: CGPoint) -> Target {
        let near: (CGPoint) -> Bool = { hypot(self.toView($0).x - viewPoint.x, self.toView($0).y - viewPoint.y) < 9 }
        if model.tool == .crop {
            if let index = cropHandlePoints.firstIndex(where: { $0.map { hypot($0.x - viewPoint.x, $0.y - viewPoint.y) < 14 } ?? false }) { return .cropHandle(index) }
            if model.pendingCrop.contains(point) { return .cropBody }
            return .create
        }
        if let selected = model.selected {
            if let index = selected.handles.firstIndex(where: near) { return .handle(selected, index) }
            if selected.contains(point, tolerance: tolerance) { return .body(selected) }
        }
        let hit = model.annotations.last { $0.kind != .spotlight && $0.contains(point, tolerance: tolerance) }
        if model.tool == .text, let hit, hit.kind == .text { return .editText(hit) }
        if model.tool == .select { return hit.map { .body($0) } ?? .none }
        return toView(region).contains(viewPoint) ? .create : .none
    }

    private func cursor(for target: Target) -> NSCursor {
        switch target {
        case .cropHandle(let index):
            let positions: [NSCursor.FrameResizePosition] = [.bottomLeft, .bottom, .bottomRight, .right, .topRight, .top, .topLeft, .left]
            return .frameResize(position: positions[index], directions: .all)
        case .handle(let item, let index):
            if item.isLinear {
                // An endpoint resizes along the line: point the resize cursor away from the other end.
                let tip = index == 0 ? item.start : item.end, other = index == 0 ? item.end : item.start
                let angle = atan2(tip.y - other.y, tip.x - other.x) * 180 / .pi
                let sectors: [NSCursor.FrameResizePosition] = [.right, .topRight, .top, .topLeft, .left, .bottomLeft, .bottom, .bottomRight]
                let sector = Int(((angle + 360 + 22.5).truncatingRemainder(dividingBy: 360)) / 45) % 8
                return .frameResize(position: sectors[sector], directions: .all)
            }
            let positions: [NSCursor.FrameResizePosition] = [.bottomLeft, .bottomRight, .topRight, .topLeft]
            return .frameResize(position: positions[index], directions: .all)
        case .body, .cropBody: return .openHand
        case .editText: return .iBeam
        case .create:
            if model.tool == .crop { return .arrow }       // outside the crop: dragging starts a new one
            return model.tool == .text ? .iBeam : .crosshair
        case .none: return .arrow
        }
    }

    private func updateCursor(_ viewPoint: CGPoint) {
        guard drag == nil else { return }
        cursor(for: target(at: viewPoint, point: toImage(viewPoint))).set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { updateCursor(convert(event.locationInWindow, from: nil)) }
    override func cursorUpdate(with event: NSEvent) { updateCursor(convert(event.locationInWindow, from: nil)) }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutTextField()
    }

    // MARK: Zoom

    override func magnify(with event: NSEvent) {
        setMagnification(magnification * (1 + event.magnification), around: convert(event.locationInWindow, from: nil))
    }

    /// Two-finger double tap toggles between the fitted view and actual pixels.
    override func smartMagnify(with event: NSEvent) {
        let actual = (1 / model.scale) / fitZoom
        let point = convert(event.locationInWindow, from: nil)
        setMagnification(abs(magnification - 1) < 0.01 && actual > 1.01 ? actual : 1, around: point)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || (!event.hasPreciseScrollingDeltas && event.modifierFlags.contains(.option)) {
            let factor = 1 + event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)
            setMagnification(magnification * factor, around: convert(event.locationInWindow, from: nil))
            return
        }
        guard magnification > 1.001 else { return }
        let speed: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
        pan.x += event.scrollingDeltaX * speed
        pan.y -= event.scrollingDeltaY * speed
        clampPan()
        afterZoomChange()
    }

    func zoomIn() { setMagnification(magnification * 1.25, around: CGPoint(x: bounds.midX, y: bounds.midY)) }
    func zoomOut() { setMagnification(magnification / 1.25, around: CGPoint(x: bounds.midX, y: bounds.midY)) }
    func zoomToFit() { magnification = 1; pan = .zero; afterZoomChange() }

    /// Changes the zoom while keeping the image point under `anchor` in place.
    private func setMagnification(_ value: CGFloat, around anchor: CGPoint) {
        let imagePoint = toImage(anchor)
        magnification = min(16, max(0.2, value))
        let centered = CGPoint(x: (bounds.width - region.width * zoom) / 2, y: (bounds.height - region.height * zoom) / 2)
        pan = CGPoint(x: anchor.x - (imagePoint.x - region.minX) * zoom - centered.x,
                      y: anchor.y - (imagePoint.y - region.minY) * zoom - centered.y)
        clampPan()
        afterZoomChange()
    }

    /// Keeps the picture on screen: centered while smaller than the view, edge-bounded when larger.
    private func clampPan() {
        let content = CGSize(width: region.width * zoom, height: region.height * zoom)
        let slackX = max(0, (content.width - bounds.width) / 2 + 36)
        let slackY = max(0, (content.height - bounds.height) / 2 + 36)
        pan.x = content.width + 72 <= bounds.width ? 0 : min(slackX, max(-slackX, pan.x))
        pan.y = content.height + 72 <= bounds.height ? 0 : min(slackY, max(-slackY, pan.y))
    }

    private func afterZoomChange() {
        refreshActiveTextField()
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    private func refreshActiveTextField() {
        if let field = textField, let id = editingTextID, let item = model.annotations.first(where: { $0.id == id }) {
            field.font = NSFont.systemFont(ofSize: item.fontSize * zoom, weight: .bold)
            field.textColor = item.color
            layoutTextField()
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch event.keyCode {
        case 51, 117: model.deleteSelected(); return                      // Delete
        case 53:                                                          // Esc
            if model.tool == .crop { model.pendingCrop = model.crop; model.tool = .select } else { model.selectedID = nil }
            return
        case 36, 76: if model.tool == .crop { model.tool = .select }; return
        default: break
        }
        if modifiers.isEmpty, let key = event.charactersIgnoringModifiers?.lowercased(), let tool = EditorTool.allCases.first(where: { $0.key == key }) {
            model.tool = (tool == .crop && model.tool == .crop) ? .select : tool
            return
        }
        // Arrow keys nudge the selection.
        if let selected = model.selected, [123, 124, 125, 126].contains(event.keyCode) {
            let step: CGFloat = (modifiers.contains(.shift) ? 10 : 1) * model.scale
            let delta: CGPoint = [123: CGPoint(x: -step, y: 0), 124: CGPoint(x: step, y: 0), 125: CGPoint(x: 0, y: -step), 126: CGPoint(x: 0, y: step)][event.keyCode]!
            _ = selected
            model.updateSelected { $0.offset(by: delta) }
            return
        }
        super.keyDown(with: event)
    }

    // MARK: Text editing

    private func beginEditing(_ item: Annotation) {
        commitText()
        editingTextID = item.id
        let field = NSTextField(string: item.text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: item.fontSize * zoom, weight: .bold)
        field.textColor = item.color
        field.delegate = self
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.placeholderString = "输入文字"
        addSubview(field)
        textField = field
        layoutTextField()
        window?.makeFirstResponder(field)
        needsDisplay = true
    }

    private func layoutTextField() {
        guard let field = textField, let id = editingTextID, let item = model.annotations.first(where: { $0.id == id }) else { return }
        var preview = item
        preview.text = field.stringValue.isEmpty ? "输入文字" : field.stringValue
        let rect = toView(preview.rect)
        field.frame = CGRect(x: rect.minX, y: rect.minY - 2, width: max(60, rect.width + 40), height: rect.height + 4)
    }

    func controlTextDidChange(_ obj: Notification) { layoutTextField() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.cancelOperation(_:)) {
            commitText(); window?.makeFirstResponder(self); return true
        }
        return false
    }
    func controlTextDidEndEditing(_ obj: Notification) { commitText() }

    private func commitText() {
        guard let field = textField, let id = editingTextID else { return }
        textField = nil
        editingTextID = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.removeFromSuperview()
        if text.isEmpty { model.annotations.removeAll { $0.id == id }; model.selectedID = nil }
        else { update(id) { $0.text = text } }
        needsDisplay = true
    }
}
