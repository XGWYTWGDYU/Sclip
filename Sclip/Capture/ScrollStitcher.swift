import CoreGraphics
import CoreVideo
import Foundation

/// Builds one tall image from consecutive frames of a scrolling area.
///
/// Every frame is reduced to a small luminance grid (each row sampled at a fixed set of columns).
/// Rows that did not move between frames at the top and bottom are a fixed header and footer
/// (sticky toolbars, tab bars); the rows between them are matched against the previous frame to find
/// how far the content scrolled, up or down. New rows are copied straight from the frame and kept as
/// strips, so memory grows with the page length rather than with the number of frames.
///
/// Floating elements inside the scrolling area ("back to bottom" buttons, chat bubbles' badges) stay
/// at the same screen position while the content moves under them. Their pixels are found by that
/// behaviour; new content is taken only from rows clear of them, and rows already captured under one
/// are redrawn once they show up in a clear row.
final class ScrollStitcher: @unchecked Sendable {
    enum Outcome {
        case unchanged
        case moved(height: Int)
        case lost          // scrolled too far between two frames to find the overlap
        case full(height: Int)
    }

    private struct Frame {
        let image: CGImage
        let gray: [UInt8]
    }

    private static let columns = 128
    let maxHeight: Int
    private(set) var width = 0
    private(set) var height = 0     // frame height in pixels

    private var reference: Frame?
    private var headerImage: CGImage?
    private var header = -1         // undecided until the first movement
    private var footer = 0
    private var strips: [(y: Int, image: CGImage)] = []
    private var top = 0, bottom = 0, position = 0
    /// Per sampled pixel: how many moves in a row it stayed put while the content under it changed.
    private var stillCounts: [UInt8] = []
    /// Viewport rows covered by a floating element.
    private var floating: [Bool] = []
    /// Viewport rows new content is taken from: the longest stretch without floating elements.
    private var clean: Range<Int> = 0..<0
    /// Which viewport row each canvas row was copied from, to know which ones need redrawing.
    private var sourceRow: [Int: Int] = [:]

    init(maxHeight: Int = 30_000) { self.maxHeight = maxHeight }

    private var moving: Int { height - header - footer }
    /// The canvas plus what the last frame shows beyond it (still waiting to pass a clean row).
    private var canvasTop: Int { min(top, position) }
    private var canvasBottom: Int { max(bottom, position + moving) }
    var totalHeight: Int { header < 0 ? height : header + (canvasBottom - canvasTop) + footer }

    // MARK: Frames

    func add(_ buffer: CVPixelBuffer) -> Outcome {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return .unchanged }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 32, h > 32 else { return .unchanged }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let gray = Self.luminance(pixels, width: w, height: h, stride: stride)

        guard let previous = reference, w == width, h == height else {
            width = w; height = h
            reference = Frame(image: Self.copyRows(pixels, width: w, stride: stride, from: 0, count: h), gray: gray)
            return .unchanged
        }
        let cols = Self.columns
        let still = cols                     // average difference of 1 per sample: the row did not change
        var fixedTop = 0
        while fixedTop < h && Self.rowDiff(previous.gray, fixedTop, gray, fixedTop) <= still { fixedTop += 1 }
        if fixedTop == h { return .unchanged }
        var fixedBottom = 0
        while fixedBottom < h - fixedTop && Self.rowDiff(previous.gray, h - 1 - fixedBottom, gray, h - 1 - fixedBottom) <= still { fixedBottom += 1 }

        if header < 0 {
            // Until the content has moved far enough, keep comparing with the first frame: a small shift
            // leaves many blank rows in place by coincidence, which would look like a fixed header or footer.
            var bandTop = min(fixedTop, h * 2 / 5), bandBottom = min(fixedBottom, h * 2 / 5)
            guard let shift = offset(from: previous.gray, to: gray, lo: bandTop, hi: h - bandBottom) else { return .lost }
            if abs(shift) < (h - bandTop - bandBottom) / 4 { return .moved(height: h) }
            // Rows that also fit the scrolled content are content, not part of a fixed band.
            while bandTop > 0 && consistent(previous.gray, gray, row: bandTop - 1, shift: shift) { bandTop -= 1 }
            while bandBottom > 0 && consistent(previous.gray, gray, row: h - bandBottom, shift: shift) { bandBottom -= 1 }
            header = bandTop
            footer = bandBottom
            headerImage = header > 0 ? previous.image.cropping(to: CGRect(x: 0, y: 0, width: w, height: header)).flatMap(Self.deepCopy) : nil
            let moving = h - header - footer
            if let strip = previous.image.cropping(to: CGRect(x: 0, y: header, width: w, height: moving)).flatMap(Self.deepCopy) {
                strips = [(0, strip)]
            }
            self.top = 0; self.bottom = moving; position = 0
            stillCounts = [UInt8](repeating: 0, count: h * cols)
            floating = [Bool](repeating: false, count: h)
            clean = header..<(h - footer)
            sourceRow = [:]
            for y in 0..<moving { sourceRow[y] = header + y }
        }

        guard let dy = offset(from: previous.gray, to: gray, lo: header, hi: h - footer) else { return .lost }
        if dy == 0 {
            reference = Frame(image: Self.copyRows(pixels, width: w, stride: stride, from: 0, count: h), gray: gray)
            return .unchanged
        }
        position += dy
        trackFloating(previous.gray, gray, shift: dy)
        let lo = header, hi = h - footer

        // Scrolling down: commit content that has reached the bottom of the clean rows.
        let below = position + (clean.upperBound - header) - bottom
        if below > 0 {
            let count = min(below, clean.upperBound - lo)
            let from = clean.upperBound - count
            strips.append((bottom, Self.copyRows(pixels, width: w, stride: stride, from: from, count: count)))
            for i in 0..<count { sourceRow[bottom + i] = from + i }
            bottom += count
        }
        // Scrolling up: the same at the top of the clean rows.
        let above = top - (position + (clean.lowerBound - header))
        if above > 0 {
            let count = min(above, hi - clean.lowerBound)
            strips.append((top - count, Self.copyRows(pixels, width: w, stride: stride, from: clean.lowerBound, count: count)))
            for i in 0..<count { sourceRow[top - count + i] = clean.lowerBound + i }
            top -= count
        }
        // Rows captured under a floating element are copied again from a clean row.
        if floating.contains(true) {
            var run: Range<Int>?
            func flush() {
                guard let r = run else { return }
                let y = position + r.lowerBound - header
                strips.append((y, Self.copyRows(pixels, width: w, stride: stride, from: r.lowerBound, count: r.count)))
                for i in 0..<r.count { sourceRow[y + i] = r.lowerBound + i }
                run = nil
            }
            for v in clean where !floating[v] {
                let y = position + v - header
                if y >= top, y < bottom, let source = sourceRow[y], floating[source] {
                    if let r = run, r.upperBound == v { run = r.lowerBound..<(v + 1) } else { flush(); run = v..<(v + 1) }
                } else { flush() }
            }
            flush()
        }
        reference = Frame(image: Self.copyRows(pixels, width: w, stride: stride, from: 0, count: h), gray: gray)
        return totalHeight >= maxHeight ? .full(height: totalHeight) : .moved(height: totalHeight)
    }

    /// Finds pixels that keep their place while the content moves under them, and the rows they cover.
    private func trackFloating(_ previous: [UInt8], _ current: [UInt8], shift: Int) {
        let cols = Self.columns
        let lo = header, hi = height - footer
        var flagged = [Bool](repeating: false, count: height)
        stillCounts.withUnsafeMutableBufferPointer { counts in
            for row in lo..<hi {
                let source = row + shift
                var hits = 0
                for c in 0..<cols {
                    let i = row * cols + c
                    let now = Int(current[i])
                    if abs(now - Int(previous[i])) > 3 { counts[i] = 0; continue }
                    // Content would have brought a different value here; something is covering it.
                    if source >= lo && source < hi && abs(now - Int(previous[source * cols + c])) > 16 {
                        counts[i] = counts[i] < 255 ? counts[i] + 1 : 255
                    }
                    if counts[i] >= 2 { hits += 1 }
                }
                flagged[row] = hits >= 2
            }
        }
        // Grow each covered stretch a little for soft shadows and anti-aliased edges.
        var covered = [Bool](repeating: false, count: height)
        let margin = max(4, height / 150)
        for row in lo..<hi where flagged[row] {
            for r in max(lo, row - margin)..<min(hi, row + margin + 1) { covered[r] = true }
        }
        floating = covered
        // The longest clear stretch; floating elements usually sit near an edge.
        var best = lo..<hi, bestLength = -1, start: Int?
        for row in lo...hi {
            if row < hi && !covered[row] { if start == nil { start = row } }
            else if let s = start {
                if row - s > bestLength { bestLength = row - s; best = s..<row }
                start = nil
            }
        }
        clean = bestLength >= max(24, (hi - lo) / 4) ? best : lo..<hi
    }

    /// Whether a row of the current frame matches the previous frame shifted by `shift` rows.
    private func consistent(_ previous: [UInt8], _ current: [UInt8], row: Int, shift: Int) -> Bool {
        let limit = Self.columns * 2
        if row + shift >= 0 && row + shift < height { return Self.rowDiff(current, row, previous, row + shift) <= limit }
        if row - shift >= 0 && row - shift < height { return Self.rowDiff(previous, row, current, row - shift) <= limit }
        return false
    }

    /// How many rows the content moved from `previous` to `current` (positive = scrolled down),
    /// nil when no shift matches well enough. Moving rows are [lo, hi).
    private func offset(from previous: [UInt8], to current: [UInt8], lo: Int, hi: Int) -> Int? {
        let cols = Self.columns
        let moving = hi - lo
        guard moving > 24 else { return nil }

        // Compare only rows with detail; blank rows match any shift.
        let bands = min(64, moving / 4)
        var samples: [Int] = []
        for band in 0..<bands {
            let start = lo + band * moving / bands, end = lo + (band + 1) * moving / bands
            var best = -1, bestDetail = 0
            for row in start..<end {
                // Rows where the picture changes vertically pin the shift down exactly;
                // the inside of a flat area matches neighbouring shifts just as well.
                var detail = 0, edge = 0
                let offset = row * cols
                for c in 1..<cols { detail += abs(Int(current[offset + c]) - Int(current[offset + c - 1])) }
                if row > lo && row + 1 < hi {
                    for c in 0..<cols {
                        edge += abs(Int(current[offset + c]) - Int(current[offset - cols + c]))
                        edge += abs(Int(current[offset + cols + c]) - Int(current[offset + c]))
                    }
                }
                let score = detail + edge * 4
                if detail > cols * 3, score > bestDetail { bestDetail = score; best = row }
            }
            if best >= 0 { samples.append(best) }
        }
        guard samples.count >= 6 else { return nil }

        let minOverlap = max(24, moving / 8)
        let limit = moving - minOverlap
        var bestShift = 0, bestCost = Int.max
        var scored: [(shift: Int, cost: Int)] = []
        // Small shifts first, so ties go to the nearer match.
        var candidates: [Int] = [0]
        for d in 1...max(1, limit) { candidates.append(d); candidates.append(-d) }
        current.withUnsafeBufferPointer { cur in
            previous.withUnsafeBufferPointer { prev in
                for dy in candidates {
                    var total = 0, used = 0
                    for row in samples {
                        let source = row + dy
                        guard source >= lo && source < hi else { continue }
                        var diff = 0
                        let a = row * cols, b = source * cols
                        for c in 0..<cols { diff += abs(Int(cur[a + c]) - Int(prev[b + c])) }
                        total += diff
                        used += 1
                        if used >= 4 && total / used >= bestCost { break }
                    }
                    guard used >= 6 else { continue }
                    let cost = total / used
                    scored.append((dy, cost))
                    if cost < bestCost { bestCost = cost; bestShift = dy }
                }
            }
        }
        // Average difference per sample under 5 (of 255) counts as the same content.
        guard bestCost <= cols * 5 else { return nil }
        // Near-ties are settled on every row of the overlap.
        let finalists = scored.filter { $0.cost <= bestCost + cols }.sorted { $0.cost < $1.cost }.prefix(12)
        guard finalists.count > 1 else { return bestShift }
        var bestFull = Int.max
        for candidate in finalists {
            let dy = candidate.shift
            let from = max(lo, lo - dy), to = min(hi, hi - dy)
            guard to - from > 0 else { continue }
            var total = 0
            for row in from..<to { total += Self.rowDiff(current, row, previous, row + dy) }
            let cost = total / (to - from)
            if cost < bestFull { bestFull = cost; bestShift = dy }
        }
        return bestShift
    }

    // MARK: Output

    /// The full image: header from the first frame, the stitched strips, footer from the last frame.
    func compose() -> CGImage? {
        guard let reference else { return nil }
        guard header >= 0 else { return reference.image }
        guard let context = Self.context(width: width, height: totalHeight) else { return nil }
        render(into: context, scale: 1)
        return context.makeImage()
    }

    /// A small version for the live preview, at most `maxWidth` pixels wide.
    func preview(maxWidth: Int) -> CGImage? {
        guard reference != nil else { return nil }
        let scale = min(1, CGFloat(maxWidth) / CGFloat(max(1, width)))
        let w = max(1, Int(CGFloat(width) * scale)), h = max(1, Int(CGFloat(totalHeight) * scale))
        guard let context = Self.context(width: w, height: h) else { return nil }
        context.interpolationQuality = .medium
        render(into: context, scale: scale)
        return context.makeImage()
    }

    private func render(into context: CGContext, scale: CGFloat) {
        guard let reference else { return }
        let total = totalHeight
        func draw(_ image: CGImage, atTop y: Int) {
            context.draw(image, in: CGRect(x: 0, y: CGFloat(total - y - image.height) * scale,
                                           width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale))
        }
        guard header >= 0 else { draw(reference.image, atTop: 0); return }
        let origin = canvasTop
        if let headerImage { draw(headerImage, atTop: 0) }
        for strip in strips { draw(strip.image, atTop: header + strip.y - origin) }
        // What the last frame shows beyond the committed rows (it includes floating elements, as on screen).
        let firstVisible = header + bottom - position
        if firstVisible < height - footer,
           let tail = reference.image.cropping(to: CGRect(x: 0, y: firstVisible, width: width, height: height - footer - firstVisible)) {
            draw(tail, atTop: header + bottom - origin)
        }
        if position < top,
           let head = reference.image.cropping(to: CGRect(x: 0, y: header, width: width, height: top - position)) {
            draw(head, atTop: header + position - origin)
        }
        if footer > 0, let foot = reference.image.cropping(to: CGRect(x: 0, y: height - footer, width: width, height: footer)) {
            draw(foot, atTop: total - footer)
        }
    }

    // MARK: Pixels

    /// Luminance at fixed columns of every row, skipping the right edge where overlay scroll bars appear.
    private static func luminance(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> [UInt8] {
        let cols = columns
        let left = max(2, width / 100)
        let right = width - max(36, width * 3 / 100)
        let span = max(1, right - left)
        let xs = (0..<cols).map { left + $0 * span / (cols - 1) }
        var gray = [UInt8](repeating: 0, count: cols * height)
        gray.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let row = pixels + y * stride
                for (c, x) in xs.enumerated() {
                    let p = row + x * 4                 // BGRA
                    out[y * cols + c] = UInt8((Int(p[2]) * 77 + Int(p[1]) * 150 + Int(p[0]) * 29) >> 8)
                }
            }
        }
        return gray
    }

    private static func rowDiff(_ a: [UInt8], _ ra: Int, _ b: [UInt8], _ rb: Int) -> Int {
        let cols = columns
        var sum = 0
        for c in 0..<cols { sum += abs(Int(a[ra * cols + c]) - Int(b[rb * cols + c])) }
        return sum
    }

    private static func context(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    }

    /// Copies rows out of the capture buffer, so the stream can reuse its buffers.
    private static func copyRows(_ pixels: UnsafePointer<UInt8>, width: Int, stride: Int, from y: Int, count: Int) -> CGImage {
        let context = context(width: width, height: max(1, count))!
        let destination = context.data!.assumingMemoryBound(to: UInt8.self)
        let destinationStride = context.bytesPerRow
        for row in 0..<count {
            memcpy(destination + row * destinationStride, pixels + (y + row) * stride, min(destinationStride, width * 4))
        }
        return context.makeImage()!
    }

    /// A crop that no longer references (and keeps alive) its full-size parent.
    private static func deepCopy(_ image: CGImage) -> CGImage? {
        guard let context = context(width: image.width, height: image.height) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
