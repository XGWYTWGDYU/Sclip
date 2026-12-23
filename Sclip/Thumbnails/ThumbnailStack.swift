import AppKit
import SwiftUI

/// Floating capture cards stacked in the bottom-right corner. Newest sits at the bottom; older cards rise.
@MainActor
final class ThumbnailStack {
    static let shared = ThumbnailStack()
    private var cards: [ThumbnailCard] = []
    private let margin: CGFloat = 18
    private let gap: CGFloat = 12
    var onEdit: ((CaptureItem) -> Void)?

    var screen: NSScreen { NSScreen.containing(NSEvent.mouseLocation) ?? NSScreen.main! }

    func add(_ item: CaptureItem) {
        let card = ThumbnailCard(item: item, stack: self)
        cards.insert(card, at: 0)
        let target = frame(for: card, index: 0)
        card.setFrame(target.offsetBy(dx: target.width + margin, dy: 0), display: false)
        card.alphaValue = 0
        card.orderFrontRegardless()
        layout(animated: true)
        card.scheduleAutoClose()
    }

    func remove(_ card: ThumbnailCard, discard: Bool = true) {
        guard let index = cards.firstIndex(where: { $0 === card }) else { return }
        cards.remove(at: index)
        let frame = card.frame
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            card.animator().setFrame(frame.offsetBy(dx: frame.width + margin * 2, dy: 0), display: true)
            card.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                card.orderOut(nil)
                // A closed card is kept under 「屏幕截图和录制」 in the clipboard panel; pinned ones come back as cards later.
                guard !PinnedImageWindow.isPinned(card.item) else { return }
                let item = card.item
                Task { @MainActor in
                    await ClipboardStore.shared.archive(item)
                    if discard { item.discardFiles() }
                }
            }
        })
        layout(animated: true)
    }

    /// Removes the card showing `item`, e.g. after it was copied from the editor.
    func discard(_ item: CaptureItem) {
        guard let card = cards.first(where: { $0.item === item }) else { return }
        remove(card)
    }

    func setHidden(_ hidden: Bool, for item: CaptureItem) {
        guard let card = cards.first(where: { $0.item === item }) else { return }
        if hidden { card.orderOut(nil) } else { card.refreshSize(); layout(animated: false); card.orderFrontRegardless() }
    }

    private func frame(for card: ThumbnailCard, index: Int) -> NSRect {
        // Windows are larger than the card by `inset` on every side, so the soft shadow is never clipped.
        let visible = screen.visibleFrame
        let inset = ThumbnailCard.inset
        var y = visible.minY + margin
        for previous in cards.prefix(index) { y += previous.cardSize.height + gap }
        return NSRect(x: visible.maxX - margin - card.cardSize.width - inset, y: y - inset, width: card.cardSize.width + inset * 2, height: card.cardSize.height + inset * 2)
    }

    private func layout(animated: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.38 : 0
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1.0)
            for (index, card) in cards.enumerated() {
                card.animator().setFrame(frame(for: card, index: index), display: true)
                card.animator().alphaValue = 1
            }
        }
    }
}

@MainActor
final class ThumbnailCard: FloatingPanel {
    static let inset: CGFloat = 16
    let item: CaptureItem
    weak var stack: ThumbnailStack?
    private(set) var cardSize: NSSize = .zero
    private var autoCloseTask: Task<Void, Never>?
    var hovering = false { didSet { if hovering { autoCloseTask?.cancel() } else { scheduleAutoClose() } } }

    init(item: CaptureItem, stack: ThumbnailStack) {
        self.item = item
        self.stack = stack
        super.init(contentRect: .zero, level: .floating)
        allowsKey = false
        hasShadow = false
        refreshSize()
    }

    func refreshSize() {
        let aspect = CGFloat(item.image.width) / max(1, CGFloat(item.image.height))
        let width: CGFloat = 200
        cardSize = NSSize(width: width, height: min(150, max(100, width / aspect)))
        let host = DraggableHostingView(rootView: ThumbnailCardView(item: item, card: self, size: cardSize))
        host.card = self
        // The window frame is driven by the stack, never by SwiftUI's preferred size.
        host.sizingOptions = []
        contentView = host
    }

    func scheduleAutoClose() {
        autoCloseTask?.cancel()
        let seconds = Preferences.shared.thumbnailAutoClose
        guard seconds > 0 else { return }
        autoCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard let self, !Task.isCancelled, !self.hovering else { return }
            self.stack?.remove(self)
        }
    }

    // MARK: Actions

    func dismissCard() { stack?.remove(self) }
    func copy() {
        item.copy()
        Toast.shared.show(item.kind == .video ? "已复制视频文件" : "已复制截图")
        stack?.remove(self, discard: item.kind == .image)
    }
    func save() {
        do {
            let url = try item.save()
            Toast.shared.show("已保存到「\(url.deletingLastPathComponent().lastPathComponent)」")
            stack?.remove(self)
        } catch { Toast.shared.error(error.localizedDescription) }
    }
    func pin() {
        PinnedImageWindow.pin(item)
        stack?.remove(self, discard: false)
    }
    func edit() { stack?.onEdit?(item) }
    func recognizeText() {
        guard let data = item.image.pngData() else { return }
        Toast.shared.show("正在识别文字…", symbol: "text.viewfinder", tint: .blue, duration: 30)
        Task { @MainActor in
            do {
                let result = try await TextRecognizer.recognize(data)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.text, forType: .string)
                Toast.shared.show("已复制识别的文字")
            } catch { Toast.shared.error(error.localizedDescription) }
        }
    }
    func showInFinder() {
        if let url = try? item.file() { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}

/// Hosting view that turns a drag into a file drag; the card disappears once the drop target accepts it.
final class DraggableHostingView<Content: View>: NSHostingView<Content> {
    private lazy var dragSource = CardDragSource(owner: self)
    weak var card: ThumbnailCard?
    private var downLocation: NSPoint?
    private var dragging = false

    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        downLocation = event.locationInWindow
        dragging = false
        super.mouseDown(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = downLocation, let card, !dragging else { super.mouseDragged(with: event); return }
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) > 5, let url = try? card.item.file() else { super.mouseDragged(with: event); return }
        dragging = true
        let draggingItem = NSDraggingItem(pasteboardWriter: url as NSURL)
        let image = card.item.preview
        let size = NSSize(width: bounds.width * 0.8, height: bounds.width * 0.8 * image.size.height / max(1, image.size.width))
        draggingItem.setDraggingFrame(NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), contents: image)
        beginDraggingSession(with: [draggingItem], event: event, source: dragSource)
        card.animator().alphaValue = 0.35
    }
    override func mouseUp(with event: NSEvent) {
        downLocation = nil
        super.mouseUp(with: event)
    }

    func dragEnded(operation: NSDragOperation) {
        dragging = false
        downLocation = nil
        guard let card else { return }
        if operation.isEmpty {
            card.animator().alphaValue = 1
        } else {
            // The receiving app may read the file lazily, so keep it on disk.
            card.stack?.remove(card, discard: false)
        }
    }
}

/// NSHostingView already implements NSDraggingSource privately, so the session reports to this object.
private final class CardDragSource: NSObject, NSDraggingSource {
    weak var owner: NSView?
    init(owner: NSView) { self.owner = owner }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic] : []
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        (owner as? DragEnding)?.dragEnded(operation: operation)
    }
}

protocol DragEnding: AnyObject { func dragEnded(operation: NSDragOperation) }
extension DraggableHostingView: DragEnding {}

// MARK: - Card view

struct ThumbnailCardView: View {
    @ObservedObject var item: CaptureItem
    weak var card: ThumbnailCard?
    @State private var hovering = false

    let size: CGSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Image(nsImage: item.cardPreview)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(width: size.width, height: size.height)
            .background(Color(white: 0.9))
            // On hover the picture turns to frosted glass behind the controls.
            .blur(radius: hovering ? 10 : 0, opaque: true)
            .overlay { if hovering { Color.white.opacity(0.12) } }
            .clipShape(shape)
            // Every control is an overlay on the fixed-size card, so nothing can be laid out past its edges.
            .overlay(alignment: .bottomLeading) {
                if item.kind == .video && !hovering {
                    Label(durationText, systemImage: "video.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3).background(Capsule().fill(.black.opacity(0.55)))
                        .padding(8)
                }
            }
            // Copy and Save sit in the middle, one action in each corner.
            .overlay {
                if hovering {
                    ZStack {
                        VStack(spacing: 6) {
                            PillButton(title: "复制") { card?.copy() }
                            PillButton(title: "保存") { card?.save() }
                        }
                        corner(.topLeading, "xmark", "关闭") { card?.dismissCard() }
                        if item.kind == .image {
                            corner(.topTrailing, "pin.fill", "钉在屏幕上") { card?.pin() }
                            corner(.bottomTrailing, "text.viewfinder", "识别文字并复制") { card?.recognizeText() }
                        } else {
                            corner(.topTrailing, "folder.fill", "在访达中显示") { card?.showInFinder() }
                        }
                        corner(.bottomLeading, "pencil", "编辑") { card?.edit() }
                    }
                    .transition(.opacity)
                }
            }
            .overlay(shape.strokeBorder(Color.white.opacity(0.35), lineWidth: 0.5))
            .background(shape.fill(Color(white: 0.5))
                .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                .shadow(color: .black.opacity(0.30), radius: 9, y: 4))
            .frame(width: size.width + ThumbnailCard.inset * 2, height: size.height + ThumbnailCard.inset * 2)
        .onHover { value in
            // One quick, uniform fade: controls are there the moment you need them.
            withAnimation(.easeOut(duration: 0.12)) { hovering = value }
            card?.hovering = value
        }
        .contextMenu {
            Button("复制") { card?.copy() }
            Button("保存") { card?.save() }
            Button("编辑…") { card?.edit() }
            if item.kind == .image {
                Button("钉在屏幕上") { card?.pin() }
                Button("识别文字并复制") { card?.recognizeText() }
            }
            Button("在访达中显示") { card?.showInFinder() }
            Divider()
            Button("关闭") { card?.dismissCard() }
        }
    }

    private var durationText: String {
        let seconds = Int(item.duration.rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func corner(_ alignment: Alignment, _ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        CircleButton(symbol: symbol, help: help, action: action)
            .padding(7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }
}

private struct CircleButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.black)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.white))
                .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                .brightness(hovering ? -0.08 : 0)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

private struct PillButton: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.black)
                .frame(width: 64, height: 26)
                .background(Capsule().fill(Color.white))
                .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                .brightness(hovering ? -0.08 : 0)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct CheckerboardBackground: View {
    var body: some View {
        Canvas { context, size in
            let tile: CGFloat = 8
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.92)))
            for row in 0..<Int(size.height / tile + 1) {
                for column in 0..<Int(size.width / tile + 1) where (row + column) % 2 == 0 {
                    context.fill(Path(CGRect(x: CGFloat(column) * tile, y: CGFloat(row) * tile, width: tile, height: tile)), with: .color(Color(white: 0.84)))
                }
            }
        }
    }
}
