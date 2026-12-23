import AppKit
import AVFoundation
import CoreImage
import Combine
import UniformTypeIdentifiers

/// A piece of a source file placed freely on a track.
/// `start` / `duration` are in the source's seconds; `offset` is where it sits on the timeline.
/// Clips sharing a `link` are the picture and sound of the same moment: they move, trim, cut and delete together.
struct TimelineClip: Identifiable, Equatable {
    var id = UUID()
    var source: Int
    var start: Double
    var duration: Double
    var offset: Double
    var speed: Double = 1
    var volume: Float = 1
    var link: UUID?
    /// Picture crop as fractions of the source frame (top-left origin). The cropped region fills the output frame.
    var crop: CGRect?

    /// Length on the timeline, after speed.
    var length: Double { duration / speed }
    var end: Double { offset + length }
}

enum TrackKind { case video, audio }

/// A lane of clips that never overlap, kept sorted by position.
/// Video tracks stack: a higher track is drawn over the ones below it.
struct Track: Identifiable, Equatable {
    var id = UUID()
    let kind: TrackKind
    var clips: [TimelineClip] = []
    /// Video: hidden. Audio: silent.
    var muted = false
}

/// One file the timeline draws from.
struct MediaSource {
    let url: URL
    let asset: AVURLAsset
    let duration: Double
    let videoTrack: AVAssetTrack?
    let audioTracks: [AVAssetTrack]
    let transform: CGAffineTransform
    let natural: CGSize       // encoded frame size
    let size: CGSize          // display size, after rotation
    let frameRate: Float
    var name: String { url.deletingPathExtension().lastPathComponent }

    static func load(_ url: URL) async throws -> MediaSource {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio)
        var transform = CGAffineTransform.identity, size = CGSize.zero, natural = CGSize.zero, rate: Float = 30
        if let video {
            let (t, frame, fps) = try await video.load(.preferredTransform, .naturalSize, .nominalFrameRate)
            transform = t
            natural = frame
            let rect = CGRect(origin: .zero, size: frame).applying(t)
            size = CGSize(width: abs(rect.width), height: abs(rect.height))
            rate = fps > 0 ? fps : 30
        }
        guard duration > 0, video != nil || !audio.isEmpty else { throw AppError.message("「\(url.lastPathComponent)」里没有可用的音视频。") }
        return MediaSource(url: url, asset: asset, duration: duration, videoTrack: video, audioTracks: audio, transform: transform, natural: natural, size: size, frameRate: rate)
    }
}

/// A drag in progress on the timeline, shown live and committed on release.
struct LiveEdit: Equatable {
    enum Mode: Equatable { case move, trimLeft, trimRight }
    var anchor: UUID
    var ids: Set<UUID>
    var mode: Mode
    /// Resolved timeline shift (move) or edge shift (trim), in seconds.
    var delta: Double = 0
    /// Track index the dragged clip lands on (move). An index past the end means a new track.
    var target: Int
    var snap: Double?
}

/// A small non-destructive editor: any number of video and audio tracks with freely placed clips,
/// played back and exported through an AVMutableComposition.
@MainActor
final class VideoEditorModel: ObservableObject {
    let url: URL
    @Published private(set) var sources: [MediaSource] = []
    @Published private(set) var tracks: [Track] = []
    @Published var selection: UUID?
    @Published var playhead: Double = 0
    @Published private(set) var isPlaying = false
    @Published var zoom: Double = 1
    @Published private(set) var thumbnails: [Int: [Int: CGImage]] = [:]
    @Published private(set) var waveforms: [Int: [Float]] = [:]
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var ready = false
    /// Bumped on every edit; the window compares it to the saved revision.
    @Published private(set) var revision = 0
    /// Scissors tool: while on, clicking a clip cuts it at that point.
    @Published var cutMode = false
    @Published var live: LiveEdit?
    /// The stretch of time that fills the timeline at zoom 1. Set when media is loaded or added, never by moving or
    /// trimming clips, so the scale stays put while you edit.
    @Published private(set) var timelineSpan: Double = 1

    static let minimumLength = 0.1
    private var thumbnailSteps: [Int: Double] = [:]
    private let waveformRate = 50.0
    let player = AVPlayer()
    private var timeObserver: Any?
    /// A short black video laid under every frame, so stretches without picture export as real black frames.
    private var filler: (asset: AVURLAsset, track: AVAssetTrack, duration: CMTime, size: CGSize)?
    private var undoStack: [([Track], CGRect?)] = []
    private var redoStack: [([Track], CGRect?)] = []
    /// Crop of the whole video as fractions of the base frame (top-left origin): the output is exactly this region.
    @Published private(set) var projectCrop: CGRect?
    @Published var cropSession: CropSession?

    init(url: URL) {
        self.url = url
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rememberFrame(at: time)
                guard self.isPlaying else { return }
                self.playhead = min(self.duration, CMTimeGetSeconds(time))
                if self.playhead >= self.duration - 0.01 { self.pause() }
            }
        }
    }

    func load() async {
        if let (asset, track) = await BlackFiller.track(), let (range, size) = try? await track.load(.timeRange, .naturalSize) {
            filler = (asset, track, range.duration, size)
        }
        do {
            let source = try await MediaSource.load(url)
            sources = [source]
            var video = Track(kind: .video), audio = Track(kind: .audio)
            let link: UUID? = source.videoTrack != nil && !source.audioTracks.isEmpty ? UUID() : nil
            if source.videoTrack != nil { video.clips = [TimelineClip(source: 0, start: 0, duration: source.duration, offset: 0, link: link)] }
            if !source.audioTracks.isEmpty { audio.clips = [TimelineClip(source: 0, start: 0, duration: source.duration, offset: 0, link: link)] }
            tracks = [video, audio]
        } catch {
            Toast.shared.error("无法读取视频：\(error.localizedDescription)")
            return
        }
        timelineSpan = max(1, duration)
        rebuild()
        ready = true
        loadPreviews(for: 0)
    }

    // MARK: Lookup

    var duration: Double { tracks.flatMap(\.clips).map(\.end).max() ?? 0 }
    var frameDuration: Double { 1 / Double(max(24, min(60, renderSource?.frameRate.rounded() ?? 30))) }

    /// Track indices of one kind, lowest layer first.
    func indices(_ kind: TrackKind) -> [Int] { tracks.indices.filter { tracks[$0].kind == kind } }
    /// Display order: top video layer first, then audio tracks.
    var displayOrder: [Int] { indices(.video).reversed() + indices(.audio) }
    func label(_ index: Int) -> String {
        let kind = tracks[index].kind
        return (kind == .video ? "V" : "A") + String((indices(kind).firstIndex(of: index) ?? 0) + 1)
    }

    func locate(_ id: UUID) -> (track: Int, clip: Int)? {
        for (t, track) in tracks.enumerated() { if let c = track.clips.firstIndex(where: { $0.id == id }) { return (t, c) } }
        return nil
    }
    func clip(_ id: UUID) -> TimelineClip? { locate(id).map { tracks[$0.track].clips[$0.clip] } }
    func trackIndex(of id: UUID) -> Int? { locate(id)?.track }

    /// The clip and everything linked to it.
    func group(_ id: UUID) -> [UUID] {
        guard let clip = clip(id) else { return [] }
        guard let link = clip.link else { return [id] }
        return tracks.flatMap(\.clips).filter { $0.link == link }.map(\.id)
    }
    func isLinked(_ id: UUID) -> Bool { group(id).count > 1 }
    func isInSelectedGroup(_ id: UUID) -> Bool {
        guard let selection, selection != id else { return false }
        return group(selection).contains(id)
    }
    var selectedClip: TimelineClip? { selection.flatMap(clip) }

    private func sortClips() { for i in tracks.indices { tracks[i].clips.sort { $0.offset < $1.offset } } }

    // MARK: Playback

    func togglePlay() { isPlaying ? pause() : play() }
    func play() {
        guard duration > 0 else { return }
        if playhead >= duration - 0.05 { seek(to: 0) }
        isPlaying = true
        player.play()
    }
    func pause() {
        isPlaying = false
        player.pause()
    }
    /// Scrolling over the picture moves through the video and the timeline follows.
    func scrub(_ event: NSEvent) {
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? -event.scrollingDeltaX : -event.scrollingDeltaY
        guard delta != 0 else { return }
        if isPlaying { pause() }
        let step = event.hasPreciseScrollingDeltas ? 1.0 / 90 : 1.0 / 6
        seek(to: playhead + Double(delta) * step)
    }

    func seek(to time: Double) {
        playhead = max(0, min(duration, time))
        let target = CMTime(seconds: playhead, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { self?.rememberFrame(at: target) } }
        }
    }
    func step(frames: Int) { if isPlaying { pause() }; seek(to: playhead + Double(frames) * frameDuration) }

    /// Every clip boundary, for jumping between edits.
    var editPoints: [Double] { Array(Set([0, duration] + tracks.flatMap(\.clips).flatMap { [$0.offset, $0.end] })).sorted() }
    func jumpToEdit(forward: Bool) {
        let points = editPoints
        let target = forward ? points.first { $0 > playhead + 0.001 } : points.last { $0 < playhead - 0.001 }
        if let target { seek(to: target) }
    }

    // MARK: History

    private func checkpoint() {
        undoStack.append((tracks, projectCrop))
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        canUndo = true
        canRedo = false
        revision += 1
    }
    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append((tracks, projectCrop))
        (tracks, projectCrop) = last
        afterHistoryChange()
    }
    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append((tracks, projectCrop))
        (tracks, projectCrop) = next
        afterHistoryChange()
    }
    private func afterHistoryChange() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        revision += 1
        if let selection, locate(selection) == nil { self.selection = nil }
        rebuild()
    }

    // MARK: Placement

    private struct Member { var track: Int; var offset: Double; var length: Double }

    private func overlaps(_ member: Member, excluding: Set<UUID>) -> Bool {
        guard member.offset >= -0.0001 else { return true }
        guard tracks.indices.contains(member.track) else { return false }   // a track still to be created is empty
        return tracks[member.track].clips.contains {
            !excluding.contains($0.id) && member.offset < $0.end - 0.0001 && $0.offset < member.offset + member.length - 0.0001
        }
    }

    /// The shift closest to `desired` at which every member fits without overlapping anything.
    private func freeShift(_ members: [Member], excluding: Set<UUID>, desired: Double) -> Double? {
        var candidates = [desired]
        for m in members {
            candidates.append(-m.offset)
            if tracks.indices.contains(m.track) {
                for c in tracks[m.track].clips where !excluding.contains(c.id) {
                    candidates.append(c.end - m.offset)
                    candidates.append(c.offset - m.length - m.offset)
                }
            }
        }
        return candidates.sorted { abs($0 - desired) < abs($1 - desired) }.first { shift in
            members.allSatisfy { !overlaps(Member(track: $0.track, offset: $0.offset + shift, length: $0.length), excluding: excluding) }
        }
    }

    /// Edges a dragged clip can snap to: the start, the playhead and other clips' edges.
    private func snapPoints(excluding: Set<UUID>) -> [Double] {
        [0, playhead] + tracks.flatMap(\.clips).filter { !excluding.contains($0.id) }.flatMap { [$0.offset, $0.end] }
    }

    private func snapped(_ edges: [Double], delta: Double, threshold: Double, excluding: Set<UUID>) -> (Double, Double?) {
        var best: (distance: Double, delta: Double, point: Double)?
        for point in snapPoints(excluding: excluding) {
            for edge in edges {
                let d = point - (edge + delta)
                if abs(d) <= threshold, abs(d) < (best?.distance ?? .infinity) { best = (abs(d), delta + d, point) }
            }
        }
        return best.map { ($0.delta, $0.point) } ?? (delta, nil)
    }

    /// The track a vertical drag lands on, among tracks of the same kind (steps count upward for video,
    /// downward for audio). Going past the outermost track means a new one.
    func shiftedTrack(_ track: Int, by steps: Int) -> Int {
        let list = indices(tracks[track].kind)
        let position = (list.firstIndex(of: track) ?? 0) + steps
        if position >= list.count { return tracks.count }
        return list[max(0, position)]
    }

    // MARK: Live dragging

    func beginDrag(_ id: UUID, mode: LiveEdit.Mode) {
        guard let track = trackIndex(of: id) else { return }
        selection = id
        live = LiveEdit(anchor: id, ids: Set(group(id)), mode: mode, target: track)
    }

    /// Updates the live drag from the pointer's travel (seconds, track steps); `threshold` is the snap distance in seconds.
    func updateDrag(delta raw: Double, trackSteps: Int, threshold: Double) {
        guard var edit = live, let anchor = clip(edit.anchor), let anchorTrack = trackIndex(of: edit.anchor) else { return }
        let ids = edit.ids
        switch edit.mode {
        case .move:
            // A linked clip keeps to its own track so the pair stays together.
            let target = ids.count > 1 ? anchorTrack : shiftedTrack(anchorTrack, by: trackSteps)
            let (delta, snap) = snapped([anchor.offset, anchor.end], delta: raw, threshold: threshold, excluding: ids)
            let members = ids.compactMap { id -> Member? in
                guard let c = clip(id), let t = trackIndex(of: id) else { return nil }
                return Member(track: id == edit.anchor ? target : t, offset: c.offset, length: c.length)
            }
            if let shift = freeShift(members, excluding: ids, desired: delta) {
                edit.delta = shift
                edit.target = target
                edit.snap = abs(shift - delta) < 0.0001 ? snap : nil
            }
        case .trimLeft, .trimRight:
            let left = edit.mode == .trimLeft
            let (delta, snap) = snapped([left ? anchor.offset : anchor.end], delta: raw, threshold: threshold, excluding: ids)
            let clamped = trimRange(ids, left: left).clamp(delta)
            edit.delta = clamped
            edit.snap = abs(clamped - delta) < 0.0001 ? snap : nil
        }
        live = edit
    }

    /// How far an edge of each clip in the group may move (timeline seconds).
    private func trimRange(_ ids: Set<UUID>, left: Bool) -> ClosedRange<Double> {
        var lower = -Double.infinity, upper = Double.infinity
        for id in ids {
            guard let (t, i) = locate(id) else { continue }
            let c = tracks[t].clips[i]
            let clips = tracks[t].clips
            if left {
                lower = max(lower, -c.start / c.speed, -c.offset)
                if i > 0 { lower = max(lower, clips[i - 1].end - c.offset) }
                upper = min(upper, c.length - Self.minimumLength)
            } else {
                lower = max(lower, Self.minimumLength - c.length)
                upper = min(upper, (sources[c.source].duration - c.start - c.duration) / c.speed)
                if i + 1 < clips.count { upper = min(upper, clips[i + 1].offset - c.end) }
            }
        }
        return lower <= upper ? lower...upper : 0...0
    }

    /// Where a clip is drawn while a drag is live.
    func displayed(_ clip: TimelineClip) -> TimelineClip {
        guard let edit = live, edit.ids.contains(clip.id) else { return clip }
        var c = clip
        switch edit.mode {
        case .move: c.offset += edit.delta
        case .trimLeft: c.offset += edit.delta; c.start += edit.delta * c.speed; c.duration -= edit.delta * c.speed
        case .trimRight: c.duration += edit.delta * c.speed
        }
        return c
    }

    func endDrag() {
        guard let edit = live, let anchorTrack = trackIndex(of: edit.anchor) else { live = nil; return }
        let movedTrack = edit.mode == .move && anchorTrack != edit.target
        guard abs(edit.delta) > 0.0001 || movedTrack else { live = nil; return }
        checkpoint()
        let updated = edit.ids.compactMap { id in clip(id).map { (id, displayed($0)) } }
        live = nil
        var target = edit.target
        if movedTrack, !tracks.indices.contains(target) { target = materialize(kind: tracks[anchorTrack].kind) }
        for (id, clip) in updated {
            guard let (t, i) = locate(id) else { continue }
            if id == edit.anchor, movedTrack, target != t {
                tracks[t].clips.remove(at: i)
                tracks[target].clips.append(clip)
            } else {
                tracks[t].clips[i] = clip
            }
        }
        sortClips()
        rebuild()
    }

    func cancelDrag() { live = nil }

    /// Adds a track of `kind` above the others (video) or below them (audio) and returns its index.
    @discardableResult
    private func materialize(kind: TrackKind) -> Int {
        let track = Track(kind: kind)
        if kind == .video {
            let at = (indices(.video).last ?? -1) + 1
            tracks.insert(track, at: at)
            return at
        }
        tracks.append(track)
        return tracks.count - 1
    }

    // MARK: Editing

    /// Cuts at the playhead: the selected clip (and its partners), or every clip under the playhead.
    func split() {
        let ids = selection.map(group) ?? tracks.flatMap(\.clips).filter { $0.offset < playhead && playhead < $0.end }.map(\.id)
        split(ids, at: playhead)
    }

    /// Cuts a clip at `time` together with everything linked to it.
    func split(clip id: UUID, at time: Double) { split(group(id), at: time) }

    private func split(_ ids: [UUID], at time: Double) {
        let targets = ids.compactMap(clip).filter { time > $0.offset + 0.03 && time < $0.end - 0.03 }
        guard !targets.isEmpty else { return }
        checkpoint()
        var renamed: [UUID: (UUID, UUID)] = [:]
        for clip in targets {
            guard let (t, i) = locate(clip.id) else { continue }
            var first = clip, second = clip
            if let link = clip.link {
                let pair = renamed[link] ?? (UUID(), UUID())
                renamed[link] = pair
                first.link = pair.0; second.link = pair.1
            }
            let local = (time - clip.offset) * clip.speed
            first.duration = local
            second.id = UUID()
            second.start = clip.start + local
            second.duration = clip.duration - local
            second.offset = time
            tracks[t].clips.replaceSubrange(i...i, with: [first, second])
        }
        // A linked clip that was not under the cut no longer matches its halves; unlink it.
        for old in renamed.keys { unlinkAll(old) }
        selection = nil
        rebuild()
    }

    private func unlinkAll(_ link: UUID) {
        for t in tracks.indices { for i in tracks[t].clips.indices where tracks[t].clips[i].link == link { tracks[t].clips[i].link = nil } }
    }

    func deleteSelected(ripple: Bool) {
        guard let selection else { return }
        delete(selection, ripple: ripple)
    }

    /// Removes a clip and its partners. Ripple closes the hole by pulling later clips left.
    func delete(_ id: UUID, ripple: Bool = false) {
        let ids = Set(group(id))
        let removed = ids.compactMap(clip)
        guard let start = removed.map(\.offset).min(), let end = removed.map(\.end).max() else { return }
        let touched = Set(ids.compactMap(trackIndex))
        checkpoint()
        for t in tracks.indices { tracks[t].clips.removeAll { ids.contains($0.id) } }
        if ripple {
            // Shift every track when the hole is empty everywhere, so the rest stays in sync; otherwise only these tracks.
            let clear = tracks.allSatisfy { track in !track.clips.contains { $0.offset < end - 0.0001 && $0.end > start + 0.0001 } }
            shift(after: end, by: -(end - start), tracks: clear ? Set(tracks.indices) : touched)
        }
        selection = nil
        rebuild()
        seek(to: min(playhead, duration))
    }

    /// Whether `time` falls in an empty stretch that has clips after it.
    func hasGap(at time: Double) -> Bool {
        let clips = tracks.flatMap(\.clips)
        return !clips.contains { $0.offset <= time && time < $0.end } && clips.contains { $0.offset > time }
    }

    /// Removes the empty stretch at `time` on every track, pulling everything after it left.
    func closeGap(at time: Double) {
        guard hasGap(at: time) else { return }
        let clips = tracks.flatMap(\.clips)
        let before = clips.map(\.end).filter { $0 <= time }.max() ?? 0
        guard let after = clips.map(\.offset).filter({ $0 > time }).min() else { return }
        checkpoint()
        shift(after: after, by: -(after - before), tracks: Set(tracks.indices))
        rebuild()
    }

    /// Moves clips starting at or after `time` on the given tracks; pairs that come apart are unlinked.
    private func shift(after time: Double, by amount: Double, tracks set: Set<Int>) {
        var moved = Set<UUID>()
        for t in set where tracks.indices.contains(t) {
            for i in tracks[t].clips.indices where tracks[t].clips[i].offset >= time - 0.0001 {
                tracks[t].clips[i].offset = max(0, tracks[t].clips[i].offset + amount)
                moved.insert(tracks[t].clips[i].id)
            }
        }
        for id in moved {
            guard let link = clip(id)?.link else { continue }
            let partners = tracks.flatMap(\.clips).filter { $0.link == link }
            if !partners.allSatisfy({ moved.contains($0.id) }) { unlinkAll(link) }
        }
    }

    /// Separates the picture and sound of a clip so they can be edited on their own.
    func unlink(_ id: UUID) {
        guard let link = clip(id)?.link else { return }
        checkpoint()
        unlinkAll(link)
    }

    // MARK: Clip settings

    /// Changes playback speed for the clip and its partners; later clips make room when it grows.
    func setSpeed(_ speed: Double, for id: UUID) {
        let ids = group(id)
        guard let clip = clip(id), abs(clip.speed - speed) > 0.001 else { return }
        checkpoint()
        let oldEnd = clip.end
        let newEnd = clip.offset + clip.duration / speed
        let touched = Set(ids.compactMap(trackIndex))
        if newEnd > oldEnd {
            let blocked = touched.contains { t in tracks[t].clips.contains { !ids.contains($0.id) && $0.offset >= oldEnd - 0.0001 && $0.offset < newEnd } }
            if blocked { shift(after: oldEnd, by: newEnd - oldEnd, tracks: touched) }
        }
        for member in ids {
            guard let (t, i) = locate(member) else { continue }
            tracks[t].clips[i].speed = speed
        }
        sortClips()
        rebuild()
    }

    func setVolume(_ volume: Float, for id: UUID) {
        guard let audio = audioClip(for: id), abs(audio.volume - volume) > 0.001 else { return }
        checkpoint()
        modifyAudio(id) { $0.volume = volume }
        rebuild()
    }

    /// Sound settings belong to the audio clips: the clip itself, or the sound linked to a video clip.
    private func modifyAudio(_ id: UUID, _ change: (inout TimelineClip) -> Void) {
        for member in group(id) {
            guard let (t, i) = locate(member), tracks[t].kind == .audio else { continue }
            change(&tracks[t].clips[i])
        }
    }
    func audioClip(for id: UUID) -> TimelineClip? {
        for member in group(id) {
            if let (t, i) = locate(member), tracks[t].kind == .audio { return tracks[t].clips[i] }
        }
        return nil
    }

    // MARK: Tracks

    func addTrack(_ kind: TrackKind) {
        checkpoint()
        materialize(kind: kind)
    }

    func removeTrack(_ index: Int) {
        guard tracks.indices.contains(index) else { return }
        checkpoint()
        for link in Set(tracks[index].clips.compactMap(\.link)) { unlinkAll(link) }
        tracks.remove(at: index)
        if let selection, locate(selection) == nil { self.selection = nil }
        rebuild()
    }

    func toggleMute(_ index: Int) {
        checkpoint()
        tracks[index].muted.toggle()
        rebuild()
    }

    // MARK: Adding files

    /// Places dropped files at `time` (end of the timeline when nil). A video's picture and sound go in as a linked pair.
    func add(_ urls: [URL], at time: Double? = nil, videoTrack: Int? = nil, audioTrack: Int? = nil) async {
        var added = false
        var cursor = time
        for url in urls {
            do {
                let source = try await MediaSource.load(url)
                let index = sources.count
                sources.append(source)
                if !added { checkpoint(); added = true }
                let hasVideo = source.videoTrack != nil, hasSound = !source.audioTracks.isEmpty
                func pick(_ wanted: Int?, _ kind: TrackKind) -> Int {
                    if let wanted, tracks.indices.contains(wanted), tracks[wanted].kind == kind { return wanted }
                    return indices(kind).first ?? materialize(kind: kind)
                }
                let v = hasVideo ? pick(videoTrack, .video) : nil
                let a = hasSound ? pick(audioTrack, .audio) : nil
                let used = [v, a].compactMap { $0 }
                let desired = cursor ?? used.map { tracks[$0].clips.map(\.end).max() ?? 0 }.max() ?? 0
                let members = used.map { Member(track: $0, offset: 0, length: source.duration) }
                let offset = freeShift(members, excluding: [], desired: max(0, desired)) ?? duration
                let link: UUID? = hasVideo && hasSound ? UUID() : nil
                if let v { tracks[v].clips.append(TimelineClip(source: index, start: 0, duration: source.duration, offset: offset, link: link)) }
                if let a { tracks[a].clips.append(TimelineClip(source: index, start: 0, duration: source.duration, offset: offset, link: link)) }
                cursor = offset + source.duration
                sortClips()
                loadPreviews(for: index)
            } catch {
                Toast.shared.error(error.localizedDescription)
            }
        }
        if added {
            timelineSpan = max(timelineSpan, duration)
            rebuild()
        }
    }

    static func isMedia(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audiovisualContent)
    }

    // MARK: Composition

    /// The frame size and rate come from the first video clip on the timeline.
    private var renderSource: MediaSource? {
        let first = indices(.video).flatMap { tracks[$0].clips }.min { $0.offset < $1.offset }
        return first.map { sources[$0.source] } ?? sources.first { $0.videoTrack != nil }
    }
    /// The uncropped frame: the first video's size.
    var baseSize: CGSize? {
        guard let source = renderSource, source.size.width > 0 else { return nil }
        return source.size
    }
    /// Pixels of the base frame kept by the whole-video crop.
    private var cropPixels: CGRect? {
        guard let base = baseSize else { return nil }
        let crop = projectCrop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        return CGRect(x: crop.minX * base.width, y: crop.minY * base.height, width: crop.width * base.width, height: crop.height * base.height)
    }
    /// The exported frame size: the cropped region, rounded to even pixels for the encoder.
    var renderSize: CGSize? {
        guard let kept = cropPixels else { return nil }
        return CGSize(width: max(2, (kept.width / 2).rounded() * 2), height: max(2, (kept.height / 2).rounded() * 2))
    }

    private struct Placed { let track: AVMutableCompositionTrack; let layer: Int; let clip: TimelineClip }

    private func makeComposition(cropped: Bool = true) throws -> (AVMutableComposition, AVMutableVideoComposition?, AVAudioMix?) {
        let composition = AVMutableComposition()
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }

        /// Lays the clips out on a composition track, leaving empty edits between them.
        func lay(_ clips: [TimelineClip], on track: AVMutableCompositionTrack, from source: (TimelineClip) -> AVAssetTrack?) throws {
            for clip in clips {
                let end = track.timeRange.end
                let at = max(end, time(clip.offset))
                if at > end { track.insertEmptyTimeRange(CMTimeRange(start: end, end: at)) }
                let range = CMTimeRange(start: time(clip.start), duration: time(clip.duration))
                if let sourceTrack = source(clip) {
                    try track.insertTimeRange(range, of: sourceTrack, at: at)
                } else {
                    track.insertEmptyTimeRange(CMTimeRange(start: at, duration: range.duration))
                }
                if abs(clip.speed - 1) > 0.001 {
                    track.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: time(clip.length))
                }
            }
        }

        // Video: one composition track per visible timeline track, lowest layer first.
        var placed: [Placed] = []
        var videoTracks: [AVMutableCompositionTrack] = []
        for (layer, t) in indices(.video).enumerated() where !tracks[t].muted && !tracks[t].clips.isEmpty {
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try lay(tracks[t].clips, on: track) { self.sources[$0.source].videoTrack }
            videoTracks.append(track)
            placed += tracks[t].clips.map { Placed(track: track, layer: layer, clip: $0) }
        }

        // Audio: each source's n-th audio track (e.g. system sound, microphone) goes to the n-th lane of the timeline track.
        let mix = AVMutableAudioMix()
        var parameters: [AVMutableAudioMixInputParameters] = []
        for t in indices(.audio) where !tracks[t].muted && !tracks[t].clips.isEmpty {
            let clips = tracks[t].clips
            let lanes = clips.map { sources[$0.source].audioTracks.count }.max() ?? 0
            for lane in 0..<lanes {
                guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try lay(clips, on: track) { lane < self.sources[$0.source].audioTracks.count ? self.sources[$0.source].audioTracks[lane] : nil }
                let input = AVMutableAudioMixInputParameters(track: track)
                for clip in clips { input.setVolume(clip.volume, at: time(clip.offset)) }
                parameters.append(input)
            }
        }
        mix.inputParameters = parameters
        let audioMix: AVAudioMix? = parameters.isEmpty ? nil : mix

        let total = composition.duration
        let render: CGSize? = cropped ? renderSize : baseSize.map { CGSize(width: max(2, ($0.width / 2).rounded() * 2), height: max(2, ($0.height / 2).rounded() * 2)) }
        let kept = cropped ? cropPixels : baseSize.map { CGRect(origin: .zero, size: $0) }
        guard let render, let kept, let base = baseSize, let rate = renderSource?.frameRate, !videoTracks.isEmpty, total > .zero else {
            return (composition, nil, audioMix)
        }
        // Keep the picture defined to the very end, so stretches with only sound render black rather than a held frame.
        for track in videoTracks where track.timeRange.end < total {
            track.insertEmptyTimeRange(CMTimeRange(start: track.timeRange.end, end: total))
        }
        // Empty edits alone are dropped at export (players then hold the last frame); a black clip underneath gives real frames.
        var background: AVMutableCompositionTrack?
        if let filler, let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let range = CMTimeRange(start: .zero, duration: filler.duration)
            do {
                try track.insertTimeRange(range, of: filler.track, at: .zero)
                track.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: total)
                background = track
            } catch {
                composition.removeTrack(track)
            }
        }
        func backgroundLayer(at time: CMTime) -> AVMutableVideoCompositionLayerInstruction? {
            guard let background, let filler else { return nil }
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: background)
            let size = filler.size
            layer.setTransform(CGAffineTransform(scaleX: render.width / max(1, size.width), y: render.height / max(1, size.height)), at: time)
            return layer
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = render
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(24, min(60, rate.rounded()))))

        // One instruction per stretch between edits, listing the clips showing there, top layer first.
        let last = total.convertScale(600, method: .roundHalfAwayFromZero).value
        var bounds = Set<Int64>([0, last])
        for p in placed { bounds.insert(time(p.clip.offset).value); bounds.insert(time(p.clip.end).value) }
        let edges = bounds.filter { $0 >= 0 && $0 <= last }.sorted()
        var instructions: [AVMutableVideoCompositionInstruction] = []
        for (a, b) in zip(edges, edges.dropFirst()) where b > a {
            let range = CMTimeRange(start: CMTime(value: a, timescale: 600), end: CMTime(value: b, timescale: 600))
            let mid = (Double(a) + Double(b)) / 2 / 600
            let showing = placed.filter { $0.clip.offset <= mid && mid < $0.clip.end }.sorted { $0.layer > $1.layer }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = range
            instruction.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            var layers: [AVMutableVideoCompositionLayerInstruction] = showing.map { p in
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: p.track)
                let (transform, cropRect) = placement(p.clip, base: base, kept: kept, render: render)
                layer.setTransform(transform, at: range.start)
                if let cropRect { layer.setCropRectangle(cropRect, at: range.start) }
                return layer
            }
            if let black = backgroundLayer(at: range.start) { layers.append(black) }
            if layers.isEmpty {
                // No filler available: a fully transparent layer leaves the black background color.
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTracks[0])
                layer.setOpacity(0, at: range.start)
                layers = [layer]
            }
            instruction.layerInstructions = layers
            instructions.append(instruction)
        }
        // The last instruction must end exactly where the composition does.
        if let final = instructions.last, final.timeRange.end != total {
            final.timeRange = CMTimeRange(start: final.timeRange.start, end: total)
        }
        videoComposition.instructions = instructions
        return (composition, videoComposition, audioMix)
    }

    /// Where a clip's picture goes in the output, keeping rotation and aspect ratio.
    /// - Uncropped clip: fitted into the base frame, then the whole-video crop cuts the output out of that frame.
    /// - Cropped clip: its region is fitted to fill the output frame itself (the crop is locked to the output's shape).
    /// Returns the layer transform and, for cropped clips, the crop rectangle in the track's own coordinates.
    private func placement(_ clip: TimelineClip, base: CGSize, kept: CGRect, render: CGSize) -> (CGAffineTransform, CGRect?) {
        let source = sources[clip.source]
        // The preferred transform can move a rotated picture off the origin; bring it back first.
        let bounds = CGRect(origin: .zero, size: source.natural).applying(source.transform)
        let upright = source.transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        let full = CGRect(origin: .zero, size: source.size)
        if let crop = clip.crop {
            let region = CGRect(x: crop.minX * full.width, y: crop.minY * full.height, width: crop.width * full.width, height: crop.height * full.height)
            let scale = min(render.width / max(1, region.width), render.height / max(1, region.height))
            let transform = upright
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: (render.width - region.width * scale) / 2 - region.minX * scale,
                                                 y: (render.height - region.height * scale) / 2 - region.minY * scale))
            return (transform, region.applying(upright.inverted()).standardized)
        }
        let scale = min(base.width / max(1, full.width), base.height / max(1, full.height))
        let transform = upright
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (base.width - full.width * scale) / 2 - kept.minX,
                                             y: (base.height - full.height * scale) / 2 - kept.minY))
        return (transform, nil)
    }

    // MARK: Crop

    /// Opens the crop editor for the whole video (the composed, uncropped frame) or one video clip (its full source frame).
    func beginCrop(_ target: CropSession.Target) {
        if isPlaying { pause() }
        Task { @MainActor in
            switch target {
            case .project:
                guard let (composition, videoComposition, _) = try? makeComposition(cropped: false), let videoComposition,
                      let base = baseSize else { return }
                let generator = AVAssetImageGenerator(asset: composition)
                generator.videoComposition = videoComposition
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                generator.maximumSize = CGSize(width: 1920, height: 1920)
                let time = CMTime(seconds: min(playhead, max(0, duration - 0.05)), preferredTimescale: 600)
                guard let image = try? await generator.image(at: time).image else { Toast.shared.error("无法读取画面。"); return }
                cropSession = CropSession(target: target, image: image, rect: projectCrop ?? CGRect(x: 0, y: 0, width: 1, height: 1),
                                          imageAspect: base.width / max(1, base.height), lockedAspect: nil)
            case .clip(let id):
                guard let clip = clip(id), let render = renderSize else { return }
                let source = sources[clip.source]
                let generator = AVAssetImageGenerator(asset: source.asset)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                generator.maximumSize = CGSize(width: 1920, height: 1920)
                let local = (playhead >= clip.offset && playhead < clip.end) ? (playhead - clip.offset) * clip.speed : 0
                let time = CMTime(seconds: clip.start + local, preferredTimescale: 600)
                guard let image = try? await generator.image(at: time).image else { Toast.shared.error("无法读取画面。"); return }
                let imageAspect = source.size.width / max(1, source.size.height)
                let locked = render.width / max(1, render.height)
                cropSession = CropSession(target: target, image: image, rect: clip.crop ?? CropSession.largest(aspect: locked, in: imageAspect),
                                          imageAspect: imageAspect, lockedAspect: locked)
            }
        }
    }

    /// Applies the crop editor's rectangle (nil removes the crop).
    func applyCrop(_ rect: CGRect?) {
        guard let session = cropSession else { return }
        cropSession = nil
        let full = rect.map { $0.width > 0.999 && $0.height > 0.999 } ?? true
        switch session.target {
        case .project:
            let value = full ? nil : rect
            guard value != projectCrop else { return }
            checkpoint()
            projectCrop = value
        case .clip(let id):
            guard let (t, i) = locate(id) else { return }
            checkpoint()
            tracks[t].clips[i].crop = rect
        }
        rebuild()
    }

    func removeCrop(clip id: UUID) {
        guard let (t, i) = locate(id), tracks[t].clips[i].crop != nil else { return }
        checkpoint()
        tracks[t].clips[i].crop = nil
        rebuild()
    }

    private func rebuild() {
        guard !tracks.flatMap(\.clips).isEmpty else { player.replaceCurrentItem(with: nil); playhead = 0; return }
        do {
            let (composition, videoComposition, audioMix) = try makeComposition()
            let item = AVPlayerItem(asset: composition)
            item.videoComposition = videoComposition
            item.audioMix = audioMix
            item.audioTimePitchAlgorithm = .spectral
            // Swapping the item blanks the player until the new one has a frame; hold the current frame over it meanwhile.
            freezeFrame = currentFrame()
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            item.add(output)
            videoOutput = output
            generation += 1
            let current = generation
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                guard item.status != .unknown else { return }
                DispatchQueue.main.async { self?.newItemReady(current) }
            }
            player.replaceCurrentItem(with: item)
            playhead = max(0, min(duration, playhead))
            if isPlaying { player.play() }
        } catch {
            Toast.shared.error("无法生成预览：\(error.localizedDescription)")
        }
    }

    @Published private(set) var freezeFrame: CGImage?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var lastBuffer: CVPixelBuffer?

    /// Keeps a reference to the latest decoded frame (cheap: no copy), for holding it during a rebuild.
    private func rememberFrame(at time: CMTime) {
        guard let output = videoOutput, output.hasNewPixelBuffer(forItemTime: time),
              let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        lastBuffer = buffer
    }
    private var statusObservation: NSKeyValueObservation?
    private var generation = 0
    private let ciContext = CIContext()

    /// The frame on screen right now, read from the current item's video output.
    private func currentFrame() -> CGImage? {
        if let item = player.currentItem { rememberFrame(at: item.currentTime()) }
        guard let buffer = lastBuffer else { return freezeFrame }
        let image = CIImage(cvPixelBuffer: buffer)
        return ciContext.createCGImage(image, from: image.extent)
    }

    /// Seeks the new item to the playhead and lifts the held frame once it has drawn.
    private func newItemReady(_ current: Int) {
        guard current == generation else { return }
        statusObservation = nil
        player.seek(to: CMTime(seconds: playhead, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                MainActor.assumeIsolated {
                    guard let self, current == self.generation else { return }
                    self.freezeFrame = nil
                }
            }
        }
    }

    func export(to url: URL, fileType: AVFileType) async throws {
        guard !tracks.flatMap(\.clips).isEmpty else { throw AppError.message("时间线是空的。") }
        let (composition, videoComposition, audioMix) = try makeComposition()
        let preset = videoComposition == nil ? AVAssetExportPresetAppleM4A : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw AppError.message("无法创建导出任务。")
        }
        session.videoComposition = videoComposition
        session.audioMix = audioMix
        session.audioTimePitchAlgorithm = .spectral
        try? FileManager.default.removeItem(at: url)
        try await session.export(to: url, as: videoComposition == nil ? .m4a : fileType)
    }

    // MARK: Thumbnails & waveform

    func thumbnail(source: Int, at time: Double) -> CGImage? {
        guard let step = thumbnailSteps[source], let images = thumbnails[source] else { return nil }
        let index = Int((time / step).rounded(.down))
        return images[index] ?? images[max(0, index - 1)] ?? images[index + 1]
    }

    func peak(source: Int, at time: Double) -> Float {
        guard let peaks = waveforms[source] else { return 0 }
        let index = Int(time * waveformRate)
        return peaks.indices.contains(index) ? peaks[index] : 0
    }

    private func loadPreviews(for index: Int) {
        let source = sources[index]
        if source.videoTrack != nil { Task { await loadThumbnails(index, source) } }
        if !source.audioTracks.isEmpty { Task { await loadWaveform(index, source) } }
    }

    private func loadThumbnails(_ index: Int, _ source: MediaSource) async {
        let count = min(120, max(8, Int(source.duration * 2)))
        let step = source.duration / Double(count)
        thumbnailSteps[index] = step
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        generator.requestedTimeToleranceBefore = CMTime(seconds: step / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: step / 2, preferredTimescale: 600)
        let times = (0..<count).map { CMTime(seconds: (Double($0) + 0.5) * step, preferredTimescale: 600) }
        for await result in generator.images(for: times) {
            guard let image = try? result.image else { continue }
            let slot = Int((CMTimeGetSeconds(result.requestedTime) / step).rounded(.down))
            thumbnails[index, default: [:]][slot] = image
        }
    }

    private func loadWaveform(_ index: Int, _ source: MediaSource) async {
        guard let track = source.audioTracks.first else { return }
        let rate = waveformRate
        let asset = source.asset
        let peaks: [Float] = await Task.detached(priority: .utility) {
            guard let reader = try? AVAssetReader(asset: asset) else { return [] }
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                                           AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: 8000]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            guard reader.canAdd(output) else { return [] }
            reader.add(output)
            reader.startReading()
            let samplesPerBucket = Int(8000 / rate)
            var peaks: [Float] = []
            var current: Int16 = 0
            var counter = 0
            while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
                let length = CMBlockBufferGetDataLength(block)
                var data = Data(count: length)
                data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                data.withUnsafeBytes { raw in
                    for sample in raw.bindMemory(to: Int16.self) {
                        current = max(current, sample == Int16.min ? Int16.max : abs(sample))
                        counter += 1
                        if counter == samplesPerBucket {
                            peaks.append(Float(current) / Float(Int16.max))
                            current = 0
                            counter = 0
                        }
                    }
                }
            }
            return peaks
        }.value
        let top = max(0.05, peaks.max() ?? 1)
        waveforms[index] = peaks.map { min(1, $0 / top) }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
    }
}

private extension ClosedRange where Bound == Double {
    func clamp(_ value: Double) -> Double { Swift.min(upperBound, Swift.max(lowerBound, value)) }
}


/// A two-second black H.264 clip in the caches folder, made once.
enum BlackFiller {
    /// The asset is returned too: a track is only usable while its asset is alive.
    static func track() async -> (AVURLAsset, AVAssetTrack)? {
        let url = AppPaths.current.caches.appendingPathComponent("black-filler.mov")
        if !FileManager.default.fileExists(atPath: url.path) {
            guard (try? await write(to: url)) != nil else { return nil }
        }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        return (asset, track)
    }

    private static func write(to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mov")
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mov)
        let side = 64
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: side, AVVideoHeightKey: side])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: side, kCVPixelBufferHeightKey as String: side])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? AppError.message("无法生成黑场。") }
        writer.startSession(atSourceTime: .zero)
        let frames = 60
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw AppError.message("无法生成黑场。") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw AppError.message("无法生成黑场。") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
            // Opaque black: alpha bytes to 255.
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<side { for x in 0..<side { base[y * row + x * 4 + 3] = 255 } }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? AppError.message("无法生成黑场。") }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temporary, to: url)
    }
}


/// The crop editor's state: what is being cropped, the frame shown, and the rectangle as fractions of that frame.
struct CropSession: Equatable {
    enum Target: Equatable { case project, clip(UUID) }
    var target: Target
    var image: CGImage
    var rect: CGRect
    /// Width / height of the frame being cropped, in real pixels.
    var imageAspect: CGFloat
    /// Width / height the crop must keep (a clip crop follows the output's shape); nil for free cropping.
    var lockedAspect: CGFloat?

    /// The biggest centered rectangle of `aspect` inside a frame of `imageAspect`, as fractions.
    static func largest(aspect: CGFloat, in imageAspect: CGFloat) -> CGRect {
        let ratio = aspect / imageAspect   // width fraction / height fraction
        if ratio >= 1 { let h = 1 / ratio; return CGRect(x: 0, y: (1 - h) / 2, width: 1, height: h) }
        return CGRect(x: (1 - ratio) / 2, y: 0, width: ratio, height: 1)
    }
}
