import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Layout

struct VideoEditorView: View {
    @ObservedObject var model: VideoEditorModel
    @ObservedObject var export: ExportState

    var body: some View {
        GeometryReader { geometry in
            let height = clampedTimeline(in: geometry.size.height)
            VStack(spacing: 0) {
                Group {
                    if let session = model.cropSession {
                        CropEditor(model: model, session: session)
                    } else {
                        PlayerSurface(player: model.player, model: model, freezeFrame: model.freezeFrame)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: .black.opacity(0.4), radius: 18, y: 8)
                    }
                }
                .padding(.horizontal, 28).padding(.top, 52).padding(.bottom, 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider().opacity(0.4)
                TransportBar(model: model)
                SplitHandle { delta in
                    let base = dragBase ?? height
                    dragBase = base
                    timelineHeight = min(geometry.size.height - 260, max(150, base - delta))
                } onEnd: {
                    dragBase = nil
                    UserDefaults.standard.set(Double(timelineHeight), forKey: "videoTimelineHeight")
                }
                TimelineArea(model: model)
                    .frame(height: height)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea()
        .overlay {
            if export.busy || !model.ready {
                ZStack {
                    Color.black.opacity(0.3)
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.large)
                        Text(export.busy ? "正在导出…" : "正在载入…").font(.system(size: 13, weight: .medium))
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .ignoresSafeArea()
            }
        }
    }

    /// The timeline's height is set by dragging the divider above it, and remembered.
    @State private var timelineHeight: CGFloat = UserDefaults.standard.double(forKey: "videoTimelineHeight") > 0
        ? UserDefaults.standard.double(forKey: "videoTimelineHeight") : 260
    @State private var dragBase: CGFloat?

    private func clampedTimeline(in total: CGFloat) -> CGFloat { min(max(150, total - 260), max(150, timelineHeight)) }
}

/// The bar between the preview and the timeline: drag it to give either more room.
private struct SplitHandle: View {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    var body: some View {
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            Capsule().fill(Color.primary.opacity(0.25)).frame(width: 36, height: 4)
        }
        .frame(height: 10)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { onDrag($0.translation.height) }
            .onEnded { _ in onEnd() })
    }
}

enum TimelineMetrics {
    static let ruler: CGFloat = 30
    static let gap: CGFloat = 6
    static let header: CGFloat = 86
    static let inset: CGFloat = 16
    static func height(_ kind: TrackKind) -> CGFloat { kind == .video ? 62 : 46 }

    static func time(_ seconds: Double, precise: Bool = true) -> String {
        let total = max(0, seconds)
        let base = String(format: "%02d:%02d", Int(total) / 60, Int(total) % 60)
        return precise ? base + String(format: ".%02d", Int((total - floor(total)) * 100)) : base
    }
}

// MARK: - Transport

private struct TransportBar: View {
    @ObservedObject var model: VideoEditorModel

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                toolButton("cursorarrow", active: !model.cutMode, help: "选择（V）：拖动移动片段，拖动两端修剪") { model.cutMode = false }
                toolButton("scissors", active: model.cutMode, help: "剪刀（C）：点击片段即在该处切开") { model.cutMode = true }
                Divider().frame(height: 20).padding(.horizontal, 4)
                toolButton("crop", active: model.projectCrop != nil, help: "裁剪整个视频的画面（输出尺寸随之改变）") { model.beginCrop(.project) }
                    .disabled(model.baseSize == nil || model.cropSession != nil)
                Text(TimelineMetrics.time(model.playhead)).foregroundStyle(.primary)
                    + Text("  /  ").foregroundStyle(.tertiary)
                    + Text(TimelineMetrics.time(model.duration)).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "minus.magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary)
                Slider(value: $model.zoom, in: 1...40).frame(width: 140).controlSize(.small)
                Image(systemName: "plus.magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .font(.system(size: 14, weight: .medium, design: .monospaced))
            HStack(spacing: 24) {
                transportButton("backward.end.fill", help: "上一个剪辑点（↑）") { model.jumpToEdit(forward: false) }
                transportButton("backward.frame.fill", help: "上一帧（←）") { model.step(frames: -1) }
                transportButton(model.isPlaying ? "pause.fill" : "play.fill", help: "播放 / 暂停（空格）", size: 22) { model.togglePlay() }
                transportButton("forward.frame.fill", help: "下一帧（→）") { model.step(frames: 1) }
                transportButton("forward.end.fill", help: "下一个剪辑点（↓）") { model.jumpToEdit(forward: true) }
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }

    private func toolButton(_ symbol: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(active ? Color.white : Color.primary)
                .frame(width: 32, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(active ? Color.accentColor : Color.primary.opacity(0.07)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func transportButton(_ symbol: String, help: String, size: CGFloat = 15, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold)).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Player

/// The player view scrubs on its own when you scroll over it; route that through the model
/// so the playhead and timeline follow.
private final class ScrubbingPlayerView: AVPlayerView {
    var onScroll: ((NSEvent) -> Void)?
    override func scrollWheel(with event: NSEvent) { onScroll?(event) }
}

/// Shows a held frame fitted like the player's picture; has no size of its own.
private final class StillView: NSView {
    var image: CGImage? {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contents = image
            isHidden = image == nil
            CATransaction.commit()
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The player, with the last frame held on top while the timeline is rebuilt, so edits never flash black.
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    let model: VideoEditorModel
    let freezeFrame: CGImage?

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let view = ScrubbingPlayerView()
        view.onScroll = { [weak model] event in model?.scrub(event) }
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        // A plain layer, not an image view: an image view's natural size would push the whole layout to the frame's pixel size.
        let still = StillView()
        for child in [view, still] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: container.leadingAnchor), child.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                child.topAnchor.constraint(equalTo: container.topAnchor), child.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        (container.subviews.last as? StillView)?.image = freezeFrame
    }
}

// MARK: - Timeline

private struct TimelineArea: View {
    @ObservedObject var model: VideoEditorModel
    @State private var hoverX: CGFloat?
    @State private var dropTargeted = false
    @State private var zoomBase: Double?

    var body: some View {
        GeometryReader { geometry in
            let viewport = max(100, geometry.size.width - TimelineMetrics.header - TimelineMetrics.inset * 2)
            // The scale comes from the loaded media, not the current cut: moving clips never rescales the timeline.
            let pps = viewport / (model.timelineSpan * 1.08) * model.zoom
            // Room past the last clip to drag things further right.
            let width = max(viewport, CGFloat(model.duration) * pps + viewport * 0.4)
            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 0) {
                    headers
                        .frame(width: TimelineMetrics.header)
                    ScrollView(.horizontal, showsIndicators: model.zoom > 1.01) {
                        content(pps: pps, width: width)
                            .frame(width: width, height: contentHeight, alignment: .topLeading)
                            .padding(.horizontal, TimelineMetrics.inset)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .simultaneousGesture(MagnifyGesture().onChanged { value in
                let base = zoomBase ?? model.zoom
                zoomBase = base
                model.zoom = min(40, max(1, base * value.magnification))
            }.onEnded { _ in zoomBase = nil })
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var contentHeight: CGFloat {
        TimelineMetrics.ruler + model.tracks.reduce(CGFloat(0)) { $0 + TimelineMetrics.gap + TimelineMetrics.height($1.kind) }
    }

    /// Top of each lane in the content, by track index.
    private var laneTops: [Int: CGFloat] {
        var y = TimelineMetrics.ruler + TimelineMetrics.gap
        var tops: [Int: CGFloat] = [:]
        for index in model.displayOrder {
            tops[index] = y
            y += TimelineMetrics.height(model.tracks[index].kind) + TimelineMetrics.gap
        }
        return tops
    }

    private var headers: some View {
        VStack(alignment: .leading, spacing: TimelineMetrics.gap) {
            Menu {
                Button("添加视频轨道") { model.addTrack(.video) }
                Button("添加音频轨道") { model.addTrack(.audio) }
            } label: {
                Label("轨道", systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .frame(height: TimelineMetrics.ruler)
            .padding(.leading, 12)
            ForEach(model.displayOrder, id: \.self) { index in
                TrackHeader(model: model, index: index)
                    .frame(height: TimelineMetrics.height(model.tracks[index].kind))
            }
        }
    }

    private func content(pps: CGFloat, width: CGFloat) -> some View {
        let visible = Double(width / pps)
        let tops = laneTops
        return ZStack(alignment: .topLeading) {
            Grid(duration: visible, pps: pps).allowsHitTesting(false)
            VStack(alignment: .leading, spacing: TimelineMetrics.gap) {
                Ruler(duration: visible, pps: pps)
                    .frame(height: TimelineMetrics.ruler)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { model.seek(to: $0.location.x / pps) })
                ForEach(model.displayOrder, id: \.self) { index in
                    TrackLane(model: model, index: index, pps: pps, laneTops: tops, hoverTime: hoverX.map { Double($0 / pps) })
                        .frame(height: TimelineMetrics.height(model.tracks[index].kind))
                }
            }
            if model.cutMode, let hoverX {
                let snapped = CutSnap.time(Double(hoverX / pps), playhead: model.playhead, pps: pps)
                Rectangle().fill(snapped == model.playhead ? Color.yellow : Color.white.opacity(0.9))
                    .frame(width: 1.5, height: contentHeight - TimelineMetrics.ruler)
                    .offset(x: CGFloat(snapped) * pps, y: TimelineMetrics.ruler)
                    .allowsHitTesting(false)
            }
            if let snap = model.live?.snap {
                Rectangle().fill(Color.yellow)
                    .frame(width: 1, height: contentHeight - TimelineMetrics.ruler)
                    .offset(x: CGFloat(snap) * pps, y: TimelineMetrics.ruler)
                    .allowsHitTesting(false)
            }
            Playhead(model: model, pps: pps)
        }
        .coordinateSpace(name: "timeline")
        .onContinuousHover(coordinateSpace: .named("timeline")) { phase in
            if case .active(let point) = phase { hoverX = point.x } else { hoverX = nil }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers, location in
            accept(providers, at: location, pps: pps, tops: tops)
        }
    }

    /// Dropped files go where they are dropped: onto that lane, at that time.
    private func accept(_ providers: [NSItemProvider], at location: CGPoint, pps: CGFloat, tops: [Int: CGFloat]) -> Bool {
        let lane = tops.first { index, top in location.y >= top && location.y < top + TimelineMetrics.height(model.tracks[index].kind) }?.key
        let time = max(0, Double(location.x / pps))
        let videoTrack = lane.flatMap { model.tracks[$0].kind == .video ? $0 : nil }
        let audioTrack = lane.flatMap { model.tracks[$0].kind == .audio ? $0 : nil }
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, VideoEditorModel.isMedia(url) { lock.lock(); urls.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { Toast.shared.error("只能拖入音频或视频文件。"); return }
            Task { await model.add(urls, at: lane == nil ? nil : time, videoTrack: videoTrack, audioTrack: audioTrack) }
        }
        return true
    }
}

private struct TrackHeader: View {
    @ObservedObject var model: VideoEditorModel
    let index: Int

    var body: some View {
        let track = model.tracks[index]
        HStack(spacing: 6) {
            Text(model.label(index))
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(track.muted ? .tertiary : .primary)
            Spacer(minLength: 0)
            Button { model.toggleMute(index) } label: {
                Image(systemName: track.kind == .video ? (track.muted ? "eye.slash" : "eye") : (track.muted ? "speaker.slash" : "speaker.wave.2"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(track.muted ? Color.orange : Color.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(track.kind == .video ? (track.muted ? "显示这条轨道" : "隐藏这条轨道") : (track.muted ? "取消静音" : "静音这条轨道"))
        }
        .padding(.leading, 14).padding(.trailing, 6)
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
        .padding(.leading, 8)
        .contextMenu {
            Button("删除轨道") { model.removeTrack(index) }
        }
    }
}

private struct Grid: View {
    let duration: Double
    let pps: CGFloat
    var body: some View {
        Canvas { context, size in
            let major = Ruler.majorStep(pps)
            var t = 0.0
            while t <= duration + 0.0001 {
                context.fill(Path(CGRect(x: CGFloat(t) * pps, y: 22, width: 1, height: size.height - 22)), with: .color(.primary.opacity(0.07)))
                t += major
            }
        }
    }
}

private struct Ruler: View {
    let duration: Double
    let pps: CGFloat
    static func majorStep(_ pps: CGFloat) -> Double {
        [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300].first { $0 * pps >= 80 } ?? 600
    }
    var body: some View {
        Canvas { context, size in
            let major = Self.majorStep(pps)
            let minor = major / 5
            var t = 0.0
            var i = 0
            while t <= duration + 0.0001 {
                let x = CGFloat(t) * pps
                if i % 5 == 0 {
                    let label = major < 1 ? String(format: "%02d:%02d.%d", Int(t) / 60, Int(t) % 60, Int(((t - floor(t)) * 10).rounded()))
                                          : String(format: "%02d:%02d", Int(t) / 60, Int(t) % 60)
                    context.draw(Text(label).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundColor(.secondary),
                                 at: CGPoint(x: x + 3, y: 2), anchor: .topLeading)
                    context.fill(Path(CGRect(x: x, y: size.height - 10, width: 1, height: 10)), with: .color(.primary.opacity(0.35)))
                } else {
                    context.fill(Path(CGRect(x: x, y: size.height - 5, width: 1, height: 5)), with: .color(.primary.opacity(0.2)))
                }
                t += minor
                i += 1
            }
        }
    }
}

private struct Playhead: View {
    @ObservedObject var model: VideoEditorModel
    let pps: CGFloat
    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "arrowtriangle.down.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.red)
                .frame(width: 14, height: 12)
            Rectangle().fill(Color.red).frame(width: 1.5)
        }
        .frame(width: 14)
        .padding(.top, TimelineMetrics.ruler - 12)
        .frame(maxHeight: .infinity, alignment: .top)
        .offset(x: CGFloat(model.playhead) * pps - 7)
        .contentShape(Rectangle().inset(by: -4))
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline")).onChanged { value in
            model.seek(to: value.location.x / pps)
        })
    }
}

private struct TrackLane: View {
    @ObservedObject var model: VideoEditorModel
    let index: Int
    let pps: CGFloat
    let laneTops: [Int: CGFloat]
    let hoverTime: Double?

    var body: some View {
        let track = model.tracks[index]
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.035))
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { value in
                    model.selection = nil
                    model.seek(to: value.location.x / pps)
                })
                .contextMenu {
                    if let time = hoverTime, model.hasGap(at: time) {
                        Button("删除空隙") { model.closeGap(at: time) }
                    }
                    Button("删除轨道") { model.removeTrack(index) }
                }
            ForEach(track.clips) { clip in
                ClipView(model: model, clip: clip, trackIndex: index, kind: track.kind, muted: track.muted, pps: pps, laneTops: laneTops)
                    .zIndex(model.live?.ids.contains(clip.id) == true ? 1 : 0)
            }
        }
        .zIndex(model.live.flatMap { model.trackIndex(of: $0.anchor) } == index ? 1 : 0)
    }
}

private struct ClipView: View {
    @ObservedObject var model: VideoEditorModel
    let clip: TimelineClip
    let trackIndex: Int
    let kind: TrackKind
    let muted: Bool
    let pps: CGFloat
    let laneTops: [Int: CGFloat]
    @State private var rawDY: CGFloat = 0
    private let edge: CGFloat = 8

    var body: some View {
        let shown = model.displayed(clip)
        let width = max(3, CGFloat(shown.length) * pps)
        let height = TimelineMetrics.height(kind)
        let selected = model.selection == clip.id
        let partner = model.isInSelectedGroup(clip.id)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ClipBody(model: model, clip: shown, kind: kind, pps: pps, linked: model.isLinked(clip.id))
            .opacity(muted ? 0.4 : 1)
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? Color.accentColor : partner ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.1),
                                        lineWidth: selected || partner ? 2.5 : 1))
            .overlay(alignment: .leading) { if selected { handle } }
            .overlay(alignment: .trailing) { if selected { handle } }
            .frame(width: width, height: height)
            .contentShape(shape)
            .shadow(color: .black.opacity(isDragged ? 0.5 : 0), radius: 8, y: 3)
            .offset(x: CGFloat(shown.offset) * pps, y: verticalOffset)
            .onContinuousHover { phase in
                guard case .active(let point) = phase else { NSCursor.arrow.set(); return }
                if model.cutMode { NSCursor.crosshair.set() }
                else if point.x < edge || point.x > width - edge { NSCursor.resizeLeftRight.set() }
                else { NSCursor.arrow.set() }
            }
            .gesture(SpatialTapGesture().onEnded { value in
                let time = clip.offset + Double(value.location.x / pps)
                if model.cutMode {
                    // The scissors snap to the playhead when the click is close to it.
                    model.split(clip: clip.id, at: CutSnap.time(time, playhead: model.playhead, pps: pps))
                } else {
                    // Selecting a clip leaves the playhead where it is.
                    model.selection = clip.id
                }
            })
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("timeline")).onChanged { value in
                guard !model.cutMode else { return }
                if model.live == nil {
                    let left = CGFloat(clip.offset) * pps, right = CGFloat(clip.end) * pps
                    let x = value.startLocation.x
                    let mode: LiveEdit.Mode = x < left + edge ? .trimLeft : x > right - edge ? .trimRight : .move
                    model.beginDrag(clip.id, mode: mode)
                }
                let step = height + TimelineMetrics.gap
                let steps = Int((value.translation.height / step).rounded())
                rawDY = value.translation.height
                model.updateDrag(delta: Double(value.translation.width / pps), trackSteps: kind == .video ? -steps : steps, threshold: Double(8 / pps))
            }.onEnded { _ in
                rawDY = 0
                model.endDrag()
            })
            .contextMenu {
                Menu("速度") {
                    ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4], id: \.self) { speed in
                        Toggle(SpeedLabel.text(speed), isOn: Binding(get: { abs(clip.speed - speed) < 0.001 }, set: { _ in model.setSpeed(speed, for: clip.id) }))
                    }
                }
                if let audio = model.audioClip(for: clip.id) {
                    Menu("音量") {
                        ForEach([0, 0.25, 0.5, 0.75, 1, 1.5, 2] as [Float], id: \.self) { volume in
                            Toggle(volume == 0 ? "静音" : "\(Int(volume * 100))%", isOn: Binding(get: { abs(audio.volume - volume) < 0.001 }, set: { _ in model.setVolume(volume, for: clip.id) }))
                        }
                    }
                }
                if kind == .video {
                    Button("裁剪此片段的画面…") { model.beginCrop(.clip(clip.id)) }
                    if clip.crop != nil { Button("取消此片段的裁剪") { model.removeCrop(clip: clip.id) } }
                    Button("裁剪整个视频…") { model.beginCrop(.project) }
                }
                Divider()
                if model.isLinked(clip.id) { Button("解除音视频链接") { model.unlink(clip.id) } }
                Button("在播放头处切开") { model.split(clip: clip.id, at: model.playhead) }
                Divider()
                Button("删除") { model.delete(clip.id) }
                Button("删除并合拢空隙") { model.delete(clip.id, ripple: true) }
            }
    }

    private var isDragged: Bool { model.live?.anchor == clip.id }

    /// A clip dragged to another track is drawn on that lane; past the last track it follows the pointer.
    private var verticalOffset: CGFloat {
        guard let edit = model.live, edit.anchor == clip.id, edit.mode == .move, edit.target != trackIndex else { return 0 }
        if let top = laneTops[edit.target], let own = laneTops[trackIndex] { return top - own }
        return rawDY
    }

    private var handle: some View {
        RoundedRectangle(cornerRadius: 1.5).fill(Color.white.opacity(0.9))
            .frame(width: 3, height: 18)
            .padding(.horizontal, 3)
            .allowsHitTesting(false)
    }
}

private struct ClipBody: View {
    @ObservedObject var model: VideoEditorModel
    let clip: TimelineClip
    let kind: TrackKind
    let pps: CGFloat
    let linked: Bool

    var body: some View {
        (kind == .video ? AnyView(filmstrip) : AnyView(waveform))
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    if linked { Image(systemName: "link").font(.system(size: 8, weight: .bold)) }
                    if clip.crop != nil { Image(systemName: "crop").font(.system(size: 8, weight: .bold)) }
                    Text(model.sources[clip.source].name).lineLimit(1)
                    if abs(clip.speed - 1) > 0.001 {
                        Text(SpeedLabel.text(clip.speed)).fontWeight(.bold)
                            .padding(.horizontal, 4).background(Capsule().fill(Color.orange.opacity(0.85)))
                    }
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.45)))
                .padding(4)
                .allowsHitTesting(false)
            }
    }

    private var filmstrip: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.25, green: 0.3, blue: 0.45)))
            let tile = size.height * 16 / 10
            var x: CGFloat = 0
            while x < size.width {
                let time = clip.start + Double((x + tile / 2) / pps) * clip.speed
                if let image = model.thumbnail(source: clip.source, at: time) {
                    context.draw(Image(decorative: image, scale: 1), in: CGRect(x: x, y: 0, width: tile, height: size.height))
                }
                x += tile
            }
        }
    }

    private var waveform: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.12, green: 0.38, blue: 0.3)))
            let length = CGFloat(clip.length) * pps
            var path = Path()
            let mid = size.height / 2 + 6
            var x: CGFloat = 0
            while x < size.width {
                let gain = CGFloat(clip.volume)
                let value = CGFloat(model.peak(source: clip.source, at: clip.start + Double(x / pps) * clip.speed)) * min(1.5, gain)
                let height = max(1, min(size.height - 18, value * (size.height - 18)))
                path.addRect(CGRect(x: x, y: mid - height / 2, width: 1.5, height: height))
                x += 2.5
            }
            context.fill(path, with: .color(Color(red: 0.45, green: 0.95, blue: 0.75).opacity(0.9)))
            // Volume other than 100%, drawn as a level line over the waveform.
            if abs(clip.volume - 1) > 0.01 {
                let level = size.height - 4 - (size.height - 18) * CGFloat(min(2, clip.volume)) / 2
                context.stroke(Path { $0.move(to: CGPoint(x: 0, y: level)); $0.addLine(to: CGPoint(x: length, y: level)) }, with: .color(.white.opacity(0.85)), lineWidth: 1.2)
            }
        }
    }
}

enum SpeedLabel {
    static func text(_ speed: Double) -> String { speed == speed.rounded() ? "\(Int(speed))×" : String(format: "%g×", speed) }
}


// MARK: - Crop editor

/// Shown in place of the player: the full frame with a crop rectangle to drag.
/// Whole video: free or preset shape, and the output becomes exactly that region (no black bars).
/// One clip: the shape follows the output frame, and the region is scaled up to fill it.
private struct CropEditor: View {
    @ObservedObject var model: VideoEditorModel
    let session: CropSession
    @State private var rect: CGRect = .zero
    @State private var aspect: CGFloat?
    @State private var dragStart: CGRect?
    private let handle: CGFloat = 22

    private var isProject: Bool { session.target == .project }
    private var locked: CGFloat? { session.lockedAspect ?? aspect }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                let frame = fitted(in: geometry.size)
                let crop = CGRect(x: frame.minX + rect.minX * frame.width, y: frame.minY + rect.minY * frame.height,
                                  width: rect.width * frame.width, height: rect.height * frame.height)
                ZStack(alignment: .topLeading) {
                    Image(decorative: session.image, scale: 1)
                        .resizable()
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                    // Dim what will be cut away.
                    Path { path in
                        path.addRect(frame)
                        path.addRect(crop)
                    }
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                    Rectangle().strokeBorder(Color.white, lineWidth: 1.5)
                        .frame(width: crop.width, height: crop.height)
                        .offset(x: crop.minX, y: crop.minY)
                        .contentShape(Rectangle())
                        .gesture(drag(frame: frame) { start, dx, dy in
                            var r = start
                            r.origin.x = min(1 - r.width, max(0, r.minX + dx))
                            r.origin.y = min(1 - r.height, max(0, r.minY + dy))
                            return r
                        })
                        .onHover { inside in if inside { NSCursor.openHand.push() } else { NSCursor.pop() } }
                    thirds(crop)
                    ForEach(0..<4, id: \.self) { corner in
                        cornerHandle(corner, crop: crop, frame: frame)
                    }
                }
            }
            controls
        }
        .onAppear {
            rect = session.rect
            aspect = nil
        }
    }

    /// Where the frame sits in the available space, keeping its real shape.
    private func fitted(in size: CGSize) -> CGRect {
        let scale = min(size.width / max(1, session.imageAspect), size.height)
        let width = session.imageAspect * scale, height = scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    private func thirds(_ crop: CGRect) -> some View {
        Path { path in
            for i in 1...2 {
                let x = crop.minX + crop.width * CGFloat(i) / 3, y = crop.minY + crop.height * CGFloat(i) / 3
                path.move(to: CGPoint(x: x, y: crop.minY)); path.addLine(to: CGPoint(x: x, y: crop.maxY))
                path.move(to: CGPoint(x: crop.minX, y: y)); path.addLine(to: CGPoint(x: crop.maxX, y: y))
            }
        }
        .stroke(Color.white.opacity(0.35), lineWidth: 0.8)
        .allowsHitTesting(false)
    }

    /// Corners: 0 top-left, 1 top-right, 2 bottom-left, 3 bottom-right. The opposite corner stays put.
    private func cornerHandle(_ corner: Int, crop: CGRect, frame: CGRect) -> some View {
        let right = corner % 2 == 1, bottom = corner >= 2
        let point = CGPoint(x: right ? crop.maxX : crop.minX, y: bottom ? crop.maxY : crop.minY)
        return Path { path in
            let l: CGFloat = 16
            let sx: CGFloat = right ? -1 : 1, sy: CGFloat = bottom ? -1 : 1
            path.move(to: CGPoint(x: point.x + sx * l, y: point.y))
            path.addLine(to: point)
            path.addLine(to: CGPoint(x: point.x, y: point.y + sy * l))
        }
        .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        .shadow(color: .black.opacity(0.4), radius: 2)
        .overlay(
            Color.clear
                .frame(width: handle * 1.6, height: handle * 1.6)
                .contentShape(Rectangle())
                .position(point)
                .onHover { inside in
                    if inside { NSCursor.frameResize(position: right == bottom ? .topLeft : .topRight, directions: .all).push() } else { NSCursor.pop() }
                }
                .gesture(drag(frame: frame) { start, dx, dy in resized(start, corner: corner, dx: dx, dy: dy) })
        )
    }

    private func resized(_ start: CGRect, corner: Int, dx: CGFloat, dy: CGFloat) -> CGRect {
        let right = corner % 2 == 1, bottom = corner >= 2
        let anchor = CGPoint(x: right ? start.minX : start.maxX, y: bottom ? start.minY : start.maxY)
        var x = (right ? start.maxX : start.minX) + dx
        var y = (bottom ? start.maxY : start.minY) + dy
        x = min(1, max(0, x)); y = min(1, max(0, y))
        let minimum: CGFloat = 0.05
        var width = max(minimum, abs(x - anchor.x)), height = max(minimum, abs(y - anchor.y))
        if let locked {
            // Fractions: width fraction / height fraction = locked / imageAspect.
            let ratio = locked / session.imageAspect
            if width / height > ratio { width = height * ratio } else { height = width / ratio }
            let maxWidth = right ? 1 - anchor.x : anchor.x, maxHeight = bottom ? 1 - anchor.y : anchor.y
            if width > maxWidth { width = maxWidth; height = width / ratio }
            if height > maxHeight { height = maxHeight; width = height * ratio }
        }
        return CGRect(x: right ? anchor.x : anchor.x - width, y: bottom ? anchor.y : anchor.y - height, width: width, height: height)
    }

    private func drag(frame: CGRect, change: @escaping (CGRect, CGFloat, CGFloat) -> CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let start = dragStart ?? rect
                dragStart = start
                rect = change(start, value.translation.width / frame.width, value.translation.height / frame.height)
            }
            .onEnded { _ in dragStart = nil }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if isProject {
                Text("裁剪整个视频").font(.system(size: 12, weight: .semibold))
                Picker("", selection: Binding(get: { aspect ?? 0 }, set: { setAspect($0 == 0 ? nil : $0) })) {
                    Text("自由").tag(CGFloat(0))
                    Text("原始比例").tag(session.imageAspect)
                    Text("16:9").tag(CGFloat(16.0 / 9))
                    Text("9:16").tag(CGFloat(9.0 / 16))
                    Text("4:3").tag(CGFloat(4.0 / 3))
                    Text("1:1").tag(CGFloat(1))
                }
                .labelsHidden()
                .frame(width: 110)
            } else {
                Text("裁剪此片段 · 比例跟随输出画面，所选区域会放大填满画面").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Text(sizeText).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            Spacer()
            Button("还原") { rect = isProject ? CGRect(x: 0, y: 0, width: 1, height: 1) : CropSession.largest(aspect: session.lockedAspect ?? 1, in: session.imageAspect) }
            Button("取消") { model.cropSession = nil }
                .keyboardShortcut(.cancelAction)
            Button(isProject ? "完成" : "应用到片段") {
                let full = rect.width > 0.999 && rect.height > 0.999
                model.applyCrop(isProject && full ? nil : rect)
            }
            .keyboardShortcut(.defaultAction)
        }
        .controlSize(.regular)
    }

    private var sizeText: String {
        guard isProject, let base = model.baseSize else { return "" }
        let w = Int((rect.width * base.width / 2).rounded() * 2), h = Int((rect.height * base.height / 2).rounded() * 2)
        return "输出 \(w) × \(h)"
    }

    private func setAspect(_ value: CGFloat?) {
        aspect = value
        guard let value else { return }
        // Fit the biggest rectangle of that shape around the current center.
        let largest = CropSession.largest(aspect: value, in: session.imageAspect)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        rect = CGRect(x: min(1 - largest.width, max(0, center.x - largest.width / 2)), y: min(1 - largest.height, max(0, center.y - largest.height / 2)),
                      width: largest.width, height: largest.height)
    }
}


/// The scissors snap to the playhead within a few points of it.
enum CutSnap {
    static func time(_ time: Double, playhead: Double, pps: CGFloat) -> Double {
        abs(time - playhead) * Double(pps) <= 8 ? playhead : time
    }
}
