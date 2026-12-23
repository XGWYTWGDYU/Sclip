import AppKit
import SwiftUI

/// Visual language shared by every floating surface: Liquid Glass on macOS 26+, vibrancy materials before that.
enum Design {
    /// Everything interactive uses the system accent color the user picked in System Settings.
    static let accent = Color.accentColor
    static let springy = Animation.spring(response: 0.34, dampingFraction: 0.78)
}

struct GlassSurface: ViewModifier {
    var cornerRadius: CGFloat
    var tint: Color?
    var interactive = false
    @available(macOS 26.0, *)
    private func glass() -> Glass {
        var glass = Glass.regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(glass(), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        }
    }
}

extension View {
    func glassSurface(cornerRadius: CGFloat = 16, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(GlassSurface(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }
    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }
}

/// A hover-highlighting icon button used across toolbars.
struct IconButton: View {
    let symbol: String
    var help: String = ""
    var active = false
    var size: CGFloat = 28
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.48, weight: .medium))
                .frame(width: size, height: size)
                .foregroundStyle(active ? Color.white : Color.primary.opacity(hovering ? 0.95 : 0.72))
                .background {
                    if active { RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).fill(Color.accentColor) }
                    else if hovering { RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).fill(Color.primary.opacity(0.08)) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Plain borderless floating panel that hosts SwiftUI and can become key without activating the app.
class FloatingPanel: NSPanel {
    var allowsKey = true
    init(contentRect: NSRect, level: NSWindow.Level = .floating, nonactivating: Bool = true) {
        super.init(contentRect: contentRect, styleMask: nonactivating ? [.borderless, .nonactivatingPanel] : [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
}

/// Transparent hosting view: SwiftUI glass draws its own shape, so the window background stays clear.
final class ClearHostingView<Content: View>: NSHostingView<Content> {
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Toast

@MainActor
final class Toast {
    static let shared = Toast()
    private var panel: FloatingPanel?
    private var hideTask: Task<Void, Never>?

    func show(_ message: String, symbol: String = "checkmark.circle.fill", tint: Color = .green, duration: TimeInterval = 1.8) {
        let view = ToastView(message: message, symbol: symbol, tint: tint)
        let host = ClearHostingView(rootView: view)
        let size = host.fittingSize
        let panel = self.panel ?? FloatingPanel(contentRect: .zero, level: .statusBar)
        panel.allowsKey = false
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.contentView = host
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 24, width: size.width, height: size.height), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
        self.panel = panel
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = 0 }, completionHandler: { panel.orderOut(nil) })
        }
    }
    func error(_ message: String) { show(message, symbol: "exclamationmark.triangle.fill", tint: .orange, duration: 3.2) }
}

private struct ToastView: View {
    let message: String
    let symbol: String
    let tint: Color
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint).font(.system(size: 15, weight: .semibold))
            Text(message).font(.system(size: 13, weight: .medium)).lineLimit(3).frame(maxWidth: 420, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassSurface(cornerRadius: 20)
        .padding(12)
    }
}

// MARK: - Helpers

enum Sound {
    static func shutter() {
        let path = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        if let sound = NSSound(contentsOfFile: path, byReference: true) { sound.play() } else { NSSound(named: "Grab")?.play() }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID { (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0 }
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    static func containing(_ point: NSPoint) -> NSScreen? { screens.first { NSMouseInRect(point, $0.frame, false) } ?? main }
}

extension CGRect {
    /// Converts between Quartz global (top-left origin) and AppKit global (bottom-left origin) coordinates.
    var flippedToAppKit: CGRect { CGRect(x: minX, y: NSScreen.primaryHeight - maxY, width: width, height: height) }
    var flippedToQuartz: CGRect { CGRect(x: minX, y: NSScreen.primaryHeight - maxY, width: width, height: height) }
}

enum FileNamer {
    static func name(prefix: String = "Sclip", ext: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(prefix) \(formatter.string(from: date)).\(ext)"
    }
    static func unique(_ folder: URL, _ name: String) -> URL {
        var url = folder.appendingPathComponent(name)
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(index)).\(ext)")
            index += 1
        }
        return url
    }
}

/// Brings one of Sclip's windows to the front without raising the others (editors, settings) that sit in the background.
@MainActor
enum AppActivation {
    static func bringForward(_ window: NSWindow?) {
        guard let window else { return }
        let wasActive = NSApp.isActive
        // Sclip's other document windows (editors, settings) that were sitting behind other apps.
        let others = NSApp.windows.filter {
            $0 !== window && $0.isVisible && !$0.isMiniaturized && !($0 is NSPanel) && $0.level == .normal && $0.styleMask.contains(.titled)
        }
        window.makeKeyAndOrderFront(nil)
        // A menu-bar app must activate forcefully, or the window can open behind the app in front.
        NSApp.activate(ignoringOtherApps: true)
        // Activating raises the app's other windows too; send them back where they were (behind other apps).
        if !wasActive { others.forEach { $0.orderBack(nil) } }
    }
}

/// Sclip is a menu-bar app; it shows a Dock icon only while one of its real windows
/// (settings, image or video editor) is open.
@MainActor
enum DockPresence {
    private static var holders: Set<ObjectIdentifier> = []
    static func show(_ owner: AnyObject) {
        holders.insert(ObjectIdentifier(owner))
        NSApp.setActivationPolicy(.regular)
    }
    static func hide(_ owner: AnyObject) {
        holders.remove(ObjectIdentifier(owner))
        DispatchQueue.main.async {
            if holders.isEmpty { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
