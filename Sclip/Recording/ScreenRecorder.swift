import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

/// Screen recording through ScreenCaptureKit's built-in file writer (no frame pumping in our process).
@MainActor
final class ScreenRecorder: NSObject, ObservableObject {
    enum Target {
        case display(NSScreen)
        case region(CGRect, NSScreen)
        case app(pid_t, NSScreen)
    }

    static let shared = ScreenRecorder()
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    var onFinished: ((URL, CGFloat) -> Void)?
    /// The current recording should be handed out as GIF (chosen in the capture hub).
    private(set) var exportsGIF = false

    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private var outputURL: URL?
    private var scale: CGFloat = 2
    private var startDate = Date()
    private var ticker: Timer?
    private var statusItem: NSStatusItem?
    private var controls: FloatingPanel?
    private var border: NSWindow?
    private var finishContinuation: CheckedContinuation<Void, Never>?
    private var discard = false

    func start(_ target: Target, gif: Bool = false, options given: RecordingOptions? = nil) async {
        exportsGIF = gif
        let options = given ?? .fromPreferences
        guard !isRecording else { return }
        do {
            try ScreenCapturer.ensurePermission()
            if options.microphone, AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            let content = try await ScreenCapturer.content()
            let screen: NSScreen
            switch target { case .display(let s), .region(_, let s), .app(_, let s): screen = s }
            guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { throw AppError.message("找不到要录制的屏幕。") }
            let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let ownWindows = ScreenCapturer.ownContentWindowIDs
            let keep = content.windows.filter { ownWindows.contains($0.windowID) }
            scale = screen.backingScaleFactor

            let filter: SCContentFilter
            let configuration = SCStreamConfiguration()
            switch target {
            case .display:
                filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: keep)
                configuration.width = even(screen.frame.width * scale)
                configuration.height = even(screen.frame.height * scale)
            case .region(let rect, _):
                filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: keep)
                let local = CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
                configuration.sourceRect = local
                configuration.width = even(rect.width * scale)
                configuration.height = even(rect.height * scale)
            case .app(let pid, _):
                guard let app = content.applications.first(where: { $0.processID == pid }) else { throw AppError.message("找不到要录制的应用。") }
                filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
                configuration.width = even(screen.frame.width * scale)
                configuration.height = even(screen.frame.height * scale)
            }
            // As many frames as the display shows (60, 120 on ProMotion screens…).
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(30, screen.maximumFramesPerSecond)))
            configuration.showsCursor = options.cursor
            configuration.showMouseClicks = options.clicks
            configuration.capturesAudio = options.systemAudio
            configuration.excludesCurrentProcessAudio = true
            configuration.captureMicrophone = options.microphone
            configuration.queueDepth = 6
            configuration.colorSpaceName = CGColorSpace.sRGB

            // Always MP4 on disk; a GIF is made from it afterwards.
            let url = AppPaths.current.captures.appendingPathComponent(FileNamer.name(prefix: "Sclip 录屏", ext: "mp4"))
            let recording = SCRecordingOutputConfiguration()
            recording.outputURL = url
            recording.outputFileType = .mp4
            recording.videoCodecType = .h264
            let output = SCRecordingOutput(configuration: recording, delegate: self)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addRecordingOutput(output)
            try await stream.startCapture()

            self.stream = stream
            self.output = output
            outputURL = url
            discard = false
            isRecording = true
            startDate = Date()
            elapsed = 0
            showChrome(for: target)
            ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        } catch {
            Toast.shared.error("无法开始录制：\(error.localizedDescription)")
            teardown()
        }
    }

    func stop(discarding: Bool = false) {
        guard isRecording, let stream else { return }
        discard = discarding
        isRecording = false
        ticker?.invalidate()
        hideChrome()
        Task { @MainActor in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                finishContinuation = continuation
                Task { @MainActor in
                    do { try await stream.stopCapture() } catch { self.resumeFinish() }
                    // Safety net in case the writer never reports completion.
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    self.resumeFinish()
                }
            }
            let url = outputURL
            teardown()
            guard let url else { return }
            if discard { try? FileManager.default.removeItem(at: url); return }
            if FileManager.default.fileExists(atPath: url.path) { onFinished?(url, scale) }
            else { Toast.shared.error("录制文件没有生成。") }
        }
    }

    private func resumeFinish() {
        finishContinuation?.resume()
        finishContinuation = nil
    }

    private func teardown() {
        stream = nil
        output = nil
        outputURL = nil
        ticker?.invalidate()
        ticker = nil
        hideChrome()
        isRecording = false
    }

    private func tick() {
        elapsed = Date().timeIntervalSince(startDate)
        statusItem?.button?.title = " " + Self.format(elapsed)
    }

    static func format(_ value: TimeInterval) -> String {
        let seconds = Int(value)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func even(_ value: CGFloat) -> Int { max(2, Int(value.rounded()) / 2 * 2) }

    // MARK: Chrome

    private func showChrome(for target: Target) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "停止录制")?
            .withSymbolConfiguration(.init(paletteColors: [.systemRed]))
        item.button?.imagePosition = .imageLeading
        item.button?.title = " 0:00"
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        statusItem = item

        let screen: NSScreen
        var anchor: CGRect
        switch target {
        case .display(let s), .app(_, let s): screen = s; anchor = s.frame
        case .region(let rect, let s):
            screen = s; anchor = rect
            let frame = rect.insetBy(dx: -3, dy: -3)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.ignoresMouseEvents = true
            window.level = .statusBar
            window.hasShadow = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            window.contentView = RegionBorderView()
            window.orderFrontRegardless()
            border = window
        }
        let host = ClearHostingView(rootView: RecordingControls(recorder: self))
        var size = host.fittingSize
        size.width += 10   // Measured width runs slightly short; leave room so labels never truncate.
        var y = anchor.minY - size.height - 4
        if y < screen.visibleFrame.minY { y = anchor.minY + 16 }
        let x = max(screen.visibleFrame.minX + 8, min(anchor.midX - size.width / 2, screen.visibleFrame.maxX - size.width - 8))
        let panel = FloatingPanel(contentRect: NSRect(x: x, y: y, width: size.width, height: size.height), level: .statusBar)
        panel.allowsKey = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        // Set explicitly, the whole panel takes the mouse; by default its see-through glass lets the
        // pointer fall through to the Dock and other windows below.
        panel.ignoresMouseEvents = false
        panel.contentView = host
        panel.orderFrontRegardless()
        controls = panel
    }

    private func hideChrome() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        controls?.orderOut(nil)
        controls = nil
        border?.orderOut(nil)
        border = nil
    }

    @objc private func statusClicked() { stop() }
}

extension ScreenRecorder: SCStreamDelegate, SCRecordingOutputDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            if self.isRecording {
                Toast.shared.error("录制已中断：\(error.localizedDescription)")
                self.stop()
            }
            self.resumeFinish()
        }
    }
    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.resumeFinish() }
    }
    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in
            Toast.shared.error("录制失败：\(error.localizedDescription)")
            self.resumeFinish()
        }
    }
}

private final class RegionBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        path.lineWidth = 2
        path.setLineDash([7, 5], count: 2, phase: 0)
        NSColor.systemRed.withAlphaComponent(0.9).setStroke()
        path.stroke()
    }
}

private struct RecordingControls: View {
    @ObservedObject var recorder: ScreenRecorder
    @State private var pulse = false
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color.red).frame(width: 9, height: 9)
                .opacity(pulse ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
                .onAppear { pulse = true }
            Text(ScreenRecorder.format(recorder.elapsed)).font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).fixedSize()
            Button { recorder.stop() } label: {
                Label("停止", systemImage: "stop.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .lineLimit(1).fixedSize()
                    .padding(.horizontal, 12).frame(height: 26).background(Capsule().fill(Color.accentColor))
            }.buttonStyle(.plain)
            IconButton(symbol: "trash", help: "放弃这段录制", size: 26) { recorder.stop(discarding: true) }
        }
        .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
        .fixedSize()
        .glassSurface(cornerRadius: 20)
        .padding(8)
    }
}

/// What a recording includes besides the picture. The record shortcut uses the settings; the capture hub
/// starts from them and lets each recording change them.
struct RecordingOptions: Equatable {
    var cursor: Bool
    var clicks: Bool
    var systemAudio: Bool
    var microphone: Bool

    @MainActor static var fromPreferences: RecordingOptions {
        let preferences = Preferences.shared
        return RecordingOptions(cursor: preferences.recordCursor, clicks: preferences.recordClicks,
                                systemAudio: preferences.recordSystemAudio, microphone: preferences.recordMicrophone)
    }
}
