import AppKit
import Combine

@MainActor
final class EditorModel: ObservableObject {
    struct Snapshot: Equatable { var annotations: [Annotation]; var crop: CGRect }

    static let palette: [NSColor] = [
        NSColor(srgbRed: 0.05, green: 0.05, blue: 0.06, alpha: 1), NSColor(srgbRed: 0.91, green: 0.27, blue: 0.27, alpha: 1),
        NSColor(srgbRed: 0.95, green: 0.57, blue: 0.20, alpha: 1), NSColor(srgbRed: 0.99, green: 0.86, blue: 0.30, alpha: 1),
        NSColor(srgbRed: 0.42, green: 0.81, blue: 0.38, alpha: 1), NSColor(srgbRed: 0.40, green: 0.80, blue: 0.76, alpha: 1),
        NSColor(srgbRed: 0.20, green: 0.48, blue: 0.96, alpha: 1), NSColor(srgbRed: 0.55, green: 0.33, blue: 0.96, alpha: 1),
        NSColor(srgbRed: 0.91, green: 0.25, blue: 0.40, alpha: 1), NSColor.white
    ]
    static let paletteNames = ["黑", "红", "橙", "黄", "绿", "青", "蓝", "紫", "粉", "白"]
    static let strokes: [CGFloat] = [2.5, 4.5, 8]
    static let fontSizePresets: [CGFloat] = [12, 14, 16, 18, 22, 26, 32, 40, 52, 64, 80]

    let base: CGImage
    let scale: CGFloat
    let renderer: AnnotationRenderer
    var imageBounds: CGRect { CGRect(x: 0, y: 0, width: base.width, height: base.height) }

    @Published var annotations: [Annotation] = []
    @Published var crop: CGRect
    @Published var pendingCrop: CGRect
    @Published var tool: EditorTool = .arrow {
        didSet {
            if oldValue == .crop && tool != .crop { applyCrop() }
            if tool == .crop && oldValue != .crop {
                pendingCrop = crop
                // Room around the image so the crop can be dragged outward to extend the canvas.
                cropCanvas = .null
                growCropCanvas()
            }
            selectedID = nil
        }
    }
    /// The area shown while cropping; the crop may extend past the image into it (filled with white).
    private(set) var cropCanvas: CGRect = .zero

    /// After each crop drag the visible area grows so the crop can keep being pulled outward.
    func growCropCanvas() {
        let room: (CGRect) -> CGRect = { $0.insetBy(dx: -max(40, $0.width * 0.25), dy: -max(40, $0.height * 0.25)) }
        cropCanvas = room(imageBounds).union(room(pendingCrop)).integral
    }
    /// Keeps a pulled-out crop within a size that can still be rendered.
    static let maxCanvasSide: CGFloat = 16000
    @Published var colorIndex = 1 { didSet { if colorIndex >= 0 { customColor = nil }; updateSelected { $0.color = color } } }
    /// A color chosen with the color picker; overrides the palette swatches until a swatch is picked again.
    @Published var customColor: NSColor?
    @Published var strokeIndex = 1 { didSet { updateSelected { if $0.kind != .text { $0.width = strokeWidth } } } }
    private var syncingSelection = false
    /// True while a continuous slider drag is in progress (only one undo checkpoint per drag).
    private var draggingFontSize = false
    /// Font size in logical points for new and selected text annotations.
    @Published var textFontSize: CGFloat = 26 {
        didSet {
            let clamped = min(120, max(10, textFontSize.rounded()))
            if clamped != textFontSize { textFontSize = clamped; return }
            guard !syncingSelection else { return }
            if draggingFontSize {
                if let selectedID, let index = annotations.firstIndex(where: { $0.id == selectedID }), annotations[index].kind == .text {
                    annotations[index].fontSize = fontSize
                }
            } else {
                updateSelected { if $0.kind == .text { $0.fontSize = fontSize } }
            }
        }
    }
    func setFontSizeDragging(_ active: Bool) {
        if active && !draggingFontSize {
            if let selectedID, let item = annotations.first(where: { $0.id == selectedID }), item.kind == .text {
                checkpoint()
            }
            draggingFontSize = true
        } else if !active {
            draggingFontSize = false
        }
    }
    @Published var selectedID: UUID? {
        didSet {
            if let item = selected, item.kind == .text {
                syncingSelection = true
                textFontSize = (item.fontSize / scale).rounded()
                syncingSelection = false
            }
        }
    }
    @Published private(set) var canUndo = false
    /// Bumped on every edit; a file editor compares it with the revision it last saved.
    @Published private(set) var revision = 0
    @Published private(set) var canRedo = false
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []

    init(image: CGImage, scale: CGFloat) {
        base = image
        self.scale = scale
        renderer = AnnotationRenderer(base: image, pixelated: AnnotationRenderer.pixelate(image, scale: scale), scale: scale)
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        crop = full
        pendingCrop = full
    }

    var color: NSColor { customColor ?? Self.palette[max(0, colorIndex)] }

    func pickCustomColor(_ color: NSColor) {
        customColor = color
        if colorIndex != -1 { colorIndex = -1 }
        updateSelected { $0.color = color }
    }
    var strokeWidth: CGFloat { Self.strokes[strokeIndex] * scale }
    var fontSize: CGFloat { textFontSize * scale }
    func stepFontSize(larger: Bool) {
        let delta: CGFloat = textFontSize >= 36 ? 4 : 2
        textFontSize = min(120, max(10, textFontSize + (larger ? delta : -delta)))
    }
    var selected: Annotation? { annotations.first { $0.id == selectedID } }

    func checkpoint() {
        undoStack.append(Snapshot(annotations: annotations, crop: crop))
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        revision += 1
        refreshHistory()
    }
    func discardCheckpoint() { _ = undoStack.popLast(); revision -= 1; refreshHistory() }
    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(Snapshot(annotations: annotations, crop: crop))
        restore(last)
    }
    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(Snapshot(annotations: annotations, crop: crop))
        restore(next)
    }
    private func restore(_ snapshot: Snapshot) {
        annotations = snapshot.annotations
        crop = snapshot.crop
        pendingCrop = snapshot.crop
        if let selectedID, !annotations.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
        revision += 1
        refreshHistory()
    }
    private func refreshHistory() { canUndo = !undoStack.isEmpty; canRedo = !redoStack.isEmpty }

    func updateSelected(_ change: (inout Annotation) -> Void) {
        guard let selectedID, let index = annotations.firstIndex(where: { $0.id == selectedID }) else { return }
        var copy = annotations[index]
        change(&copy)
        guard copy != annotations[index] else { return }
        checkpoint()
        annotations[index] = copy
    }

    func deleteSelected() {
        guard let selectedID else { return }
        checkpoint()
        annotations.removeAll { $0.id == selectedID }
        self.selectedID = nil
    }

    func applyCrop() {
        let rect = pendingCrop.integral
        guard rect.width >= 8, rect.height >= 8, rect != crop else { return }
        checkpoint()
        crop = rect
    }
    func resetCrop() { pendingCrop = imageBounds }

    func render() -> CGImage? { renderer.export(annotations, crop: crop) }
}
