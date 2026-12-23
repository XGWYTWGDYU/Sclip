import Accelerate
import CoreGraphics
import Foundation

/// PP-OCRv5 (mobile) text detection and recognition on ONNX Runtime, entirely in-process.
///
/// A Swift port of the PaddleX OCR pipeline defaults: DB text detection (DetResizeForTest limit_type=min,
/// DBPostProcess with quad boxes and fast score) followed by CTC line recognition, one line per run.
/// Images are fed in BGR order with PaddleOCR's normalization, so results match the Python pipeline closely.
final class PPOCR: @unchecked Sendable {
    /// Compiled GPU models live in the caches folder; the version suffix changes whenever the bundled model does.
    static let shared = try? PPOCR(gpuCache: AppPaths.current.caches.appendingPathComponent("OCRDetector-ppocrv5-v1", isDirectory: true))
    /// Stage timings for measurement (stage name, seconds); unused in normal runs.
    nonisolated(unsafe) static var timing: ((String, Double) -> Void)?
    private func measure<T>(_ stage: String, _ work: () throws -> T) rethrows -> T {
        guard let timing = Self.timing else { return try work() }
        let start = CFAbsoluteTimeGetCurrent()
        let result = try work()
        timing(stage, CFAbsoluteTimeGetCurrent() - start)
        return result
    }

    private let detector: OnnxRuntime.Session
    private let recognizer: OnnxRuntime.Session
    /// GPU text detection (Core ML, fp32): one compiled model per exact input size, so results equal the CPU's.
    /// A size seen for the first time runs on the CPU while that size compiles in the background for next time.
    private let gpu: GPUDetectors?
    private let characters: [String]

    // PaddleX OCR pipeline defaults for PP-OCRv5.
    private let limitSide = 64, maxSide = 4000
    private let threshold: Float = 0.3, boxThreshold: Float = 0.6, unclipRatio = 1.5
    private let lineHeight = 48, minLineWidth = 320, maxLineWidth = 3200

    /// `folder` holds ppocrv5_det.onnx, ppocrv5_rec.onnx and ppocrv5_dict.txt (the app's resources by default).
    /// `gpuCache`: where compiled GPU models are kept; nil keeps detection on the CPU.
    init(folder: URL? = Bundle.main.resourceURL, gpuCache: URL? = nil) throws {
        guard let runtime = OnnxRuntime.shared, let folder,
              let text = try? String(contentsOf: folder.appendingPathComponent("ppocrv5_dict.txt"), encoding: .utf8)
        else { throw AppError.message("OCR 模型缺失。") }
        let det = folder.appendingPathComponent("ppocrv5_det.onnx"), rec = folder.appendingPathComponent("ppocrv5_rec.onnx")
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        detector = try runtime.session(det, threads: min(8, cores))
        // Lines are recognized in parallel, one core each: a single line is too small to split.
        recognizer = try runtime.session(rec, threads: 1)
        gpu = gpuCache.map { GPUDetectors(model: det, cache: $0) }
        var list = text.components(separatedBy: "\n")
        if list.last == "" { list.removeLast() }
        characters = ["blank"] + list + [" "]
    }

    /// All text in the image, one detected line per output line, top to bottom.
    func recognize(_ cgImage: CGImage) throws -> String {
        guard let image = measure("1 读取像素", { Pixels(cgImage) }) else { throw AppError.message("无法读取图片。") }
        let boxes = try detect(image)
        let crops = measure("5 裁切文字行") { boxes.compactMap { crop(image, $0) }.filter { $0.width > 0 && $0.height > 0 } }
        var texts = [String](repeating: "", count: crops.count)
        var failure: Error?
        let lock = NSLock()
        // Longest lines first, so the slowest work starts right away.
        let order = crops.indices.sorted { Double(crops[$0].width) / Double(crops[$0].height) > Double(crops[$1].width) / Double(crops[$1].height) }
        let recognitionStart = CFAbsoluteTimeGetCurrent()
        defer { Self.timing?("6 识别（并行）", CFAbsoluteTimeGetCurrent() - recognitionStart) }
        DispatchQueue.concurrentPerform(iterations: order.count) { n in
            let index = order[n]
            do {
                let text = try recognizeLine(crops[index])
                lock.lock(); texts[index] = text; lock.unlock()
            } catch {
                lock.lock(); failure = error; lock.unlock()
            }
        }
        if let failure, texts.allSatisfy(\.isEmpty) { throw failure }
        return texts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
    }

    // MARK: Detection

    private func detect(_ source: Pixels) throws -> [[Point]] {
        var image = source
        if image.height + image.width < 64 { image = image.padded(width: max(32, image.width), height: max(32, image.height)) }
        let height = image.height, width = image.width
        let ratio = min(height, width) < limitSide ? Double(limitSide) / Double(min(height, width)) : 1
        var resizedH = Int(Double(height) * ratio), resizedW = Int(Double(width) * ratio)
        if max(resizedH, resizedW) > maxSide {
            let scale = Double(maxSide) / Double(max(resizedH, resizedW))
            resizedH = Int(Double(resizedH) * scale); resizedW = Int(Double(resizedW) * scale)
        }
        resizedH = max(Int((Double(resizedH) / 32).rounded(.toNearestOrEven)) * 32, 32)
        resizedW = max(Int((Double(resizedW) / 32).rounded(.toNearestOrEven)) * 32, 32)
        let resized = measure("2 检测预处理") { (resizedW, resizedH) == (width, height) ? image : image.resized(width: resizedW, height: resizedH) }

        // BGR planes, ImageNet mean/std applied in that channel order (as PaddleOCR does with OpenCV images).
        let mean: [Float] = [0.485, 0.456, 0.406], std: [Float] = [0.229, 0.224, 0.225]
        let plane = resizedW * resizedH
        var input = [Float](repeating: 0, count: 3 * plane)
        resized.pixels.withUnsafeBufferPointer { px in
            for i in 0..<plane {
                for c in 0..<3 { input[c * plane + i] = (Float(px[i * 3 + c]) / 255 - mean[c]) / std[c] }
            }
        }
        let prediction: [Float]
        if let gpu, let session = gpu.session(height: resizedH, width: resizedW) {
            let (out, shape) = try measure("3 检测模型") { try session.run(&input, shape: [1, 3, Int64(resizedH), Int64(resizedW)]) }
            guard shape.count == 4, shape[2] == resizedH, shape[3] == resizedW else { return [] }
            prediction = out
        } else {
            let (out, shape) = try measure("3 检测模型") { try detector.run(&input, shape: [1, 3, Int64(resizedH), Int64(resizedW)]) }
            guard shape.count == 4, shape[2] == resizedH, shape[3] == resizedW else { return [] }
            prediction = out
        }
        return measure("4 文字框后处理") { boxes(prediction, width: resizedW, height: resizedH, destWidth: width, destHeight: height) }
    }

    private func boxes(_ prediction: [Float], width: Int, height: Int, destWidth: Int, destHeight: Int) -> [[Point]] {
        var bitmap = prediction.map { $0 > threshold }
        var result: [[Point]] = []
        var stack: [Int] = []
        var found = 0
        for start in 0..<bitmap.count where bitmap[start] {
            // One connected region of text pixels (8-neighbourhood, like OpenCV's outer contours).
            var pixels: [Point] = []
            bitmap[start] = false
            stack.append(start)
            while let index = stack.popLast() {
                let x = index % width, y = index / width
                pixels.append(Point(Double(x), Double(y)))
                for dy in -1...1 { for dx in -1...1 where dx != 0 || dy != 0 {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                    let n = ny * width + nx
                    if bitmap[n] { bitmap[n] = false; stack.append(n) }
                } }
            }
            found += 1
            if found > 1000 { break }
            let enclosing = Geometry.minAreaRect(Geometry.convexHull(pixels))
            let (rect, side) = Geometry.miniBox(enclosing.corners)
            guard side >= 3, score(prediction, width: width, height: height, box: rect) >= boxThreshold else { continue }
            // Grow the box (pyclipper offset with round joins: the bounding rectangle grows by `distance` on every side).
            let distance = Geometry.area(rect) * unclipRatio / Geometry.perimeter(rect)
            let grown = enclosing.expanded(by: distance)
            let (box, grownSide) = Geometry.miniBox(grown.corners)
            guard grownSide >= 5 else { continue }
            let sx = Double(destWidth) / Double(width), sy = Double(destHeight) / Double(height)
            result.append(box.map { Point(min(Double(destWidth), max(0, ($0.x * sx).rounded())), min(Double(destHeight), max(0, ($0.y * sy).rounded()))) })
        }
        // Reading order: top to bottom, then left to right within a line.
        result.sort { ($0[0].y, $0[0].x) < ($1[0].y, $1[0].x) }
        if result.count > 1 {
            for i in 0..<(result.count - 1) {
                var j = i
                while j >= 0, abs(result[j + 1][0].y - result[j][0].y) < 10, result[j + 1][0].x < result[j][0].x {
                    result.swapAt(j, j + 1)
                    j -= 1
                }
            }
        }
        return result
    }

    /// Mean probability inside the box ("fast" box score).
    private func score(_ prediction: [Float], width: Int, height: Int, box: [Point]) -> Float {
        let xs = box.map(\.x), ys = box.map(\.y)
        let xmin = max(0, min(Int(floor(xs.min()!)), width - 1)), xmax = max(0, min(Int(ceil(xs.max()!)), width - 1))
        let ymin = max(0, min(Int(floor(ys.min()!)), height - 1)), ymax = max(0, min(Int(ceil(ys.max()!)), height - 1))
        let polygon = box.map { Point(Double(Int($0.x)), Double(Int($0.y))) }
        var sum: Float = 0, count = 0
        for y in ymin...ymax {
            for x in xmin...xmax where Geometry.contains(polygon, Point(Double(x), Double(y))) {
                sum += prediction[y * width + x]
                count += 1
            }
        }
        return count > 0 ? sum / Float(count) : 0
    }

    // MARK: Line crops

    /// The text line straightened out of the image (perspective warp, bicubic, edges repeated); tall lines are turned.
    private func crop(_ image: Pixels, _ points: [Point]) -> Pixels? {
        let (box, _) = Geometry.miniBox(Geometry.minAreaRect(points.map { Point(Double(Int($0.x)), Double(Int($0.y))) }).corners)
        let w = Int(max(box[0].distance(to: box[1]), box[2].distance(to: box[3])))
        let h = Int(max(box[0].distance(to: box[3]), box[1].distance(to: box[2])))
        guard w > 0, h > 0 else { return nil }
        let target = [Point(0, 0), Point(Double(w), 0), Point(Double(w), Double(h)), Point(0, Double(h))]
        guard let map = Geometry.homography(from: target, to: box) else { return nil }
        let warped = image.warped(width: w, height: h, map: map)
        return Double(warped.height) / Double(warped.width) >= 1.5 ? warped.rotatedCounterClockwise() : warped
    }

    // MARK: Recognition

    private func recognizeLine(_ line: Pixels) throws -> String {
        let resizedWidth = min(maxLineWidth, Int(ceil(Double(lineHeight) * Double(line.width) / Double(line.height))))
        let width = max(minLineWidth, resizedWidth)
        let resized = line.resized(width: resizedWidth, height: lineHeight)
        let plane = width * lineHeight
        var input = [Float](repeating: 0, count: 3 * plane)
        resized.pixels.withUnsafeBufferPointer { px in
            for y in 0..<lineHeight {
                for x in 0..<resizedWidth {
                    let source = (y * resizedWidth + x) * 3
                    for c in 0..<3 { input[c * plane + y * width + x] = (Float(px[source + c]) / 255 - 0.5) / 0.5 }
                }
            }
        }
        let (output, shape) = try recognizer.run(&input, shape: [1, 3, Int64(lineHeight), Int64(width)])
        guard shape.count == 3 else { return "" }
        let steps = shape[1], classes = shape[2]
        // CTC greedy decoding: best class per step, repeats merged, blanks dropped.
        var text = ""
        var previous = -1
        output.withUnsafeBufferPointer { values in
            for t in 0..<steps {
                let row = UnsafeBufferPointer(rebasing: values[(t * classes)..<((t + 1) * classes)])
                let best = Int(vDSP.indexOfMaximum(row).0)
                if best != previous, best != 0, best < characters.count { text += characters[best] }
                previous = best
            }
        }
        return text
    }
}

// MARK: - GPU detection

/// Compiled Core ML detection models, one per exact input size (multiples of 32), kept on disk between launches.
/// Fixed sizes let Core ML put the whole graph on the GPU; exact sizes (no padding) keep results identical to the CPU.
final class GPUDetectors: @unchecked Sendable {
    private let model: URL
    private let cache: URL
    private let lock = NSLock()
    private var loaded: [String: OnnxRuntime.Session] = [:]
    private var recent: [String] = []
    private var compiling: Set<String> = []
    private var seenOnce: Set<String> = []
    private var evictWorkItem: DispatchWorkItem?
    private var disabled = false
    private let queue = DispatchQueue(label: "app.sclip.ocr.gpu", qos: .utility)
    private let maxLoaded = 2, maxOnDisk = 16   // ~9 MB on disk, ~80-250 MB in GPU memory per loaded size
    private let idleTimeout: TimeInterval = 60

    init(model: URL, cache: URL) {
        self.model = model
        self.cache = cache
    }

    /// The GPU model for this size if it is ready (loading it from disk when compiled earlier); otherwise nil,
    /// and sizes seen more than once start compiling in the background.
    func session(height: Int, width: Int) -> OnnxRuntime.Session? {
        let key = "\(height)x\(width)"
        lock.lock()
        if disabled { lock.unlock(); return nil }
        if let session = loaded[key] {
            touch(key)
            scheduleEviction()
            lock.unlock()
            return session
        }
        let ready = FileManager.default.fileExists(atPath: folder(key).appendingPathComponent("ready").path)
        let shouldCompile = !ready && !seenOnce.insert(key).inserted
        lock.unlock()
        if ready, let session = try? make(key, height: height, width: width) {
            lock.lock(); keep(session, key); lock.unlock()
            return session
        }
        if shouldCompile { compileLater(key, height: height, width: width) }
        return nil
    }

    private func folder(_ key: String) -> URL { cache.appendingPathComponent(key, isDirectory: true) }

    private func make(_ key: String, height: Int, width: Int) throws -> OnnxRuntime.Session {
        guard let runtime = OnnxRuntime.shared else { throw AppError.message("ONNX Runtime 不可用。") }
        let directory = folder(key)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Core ML's compiled-model cache is keyed by the model path: each size gets a path (and folder) of its own.
        let link = directory.appendingPathComponent("ppocrv5_det.onnx")
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != model.path {
            try? FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: model)
        }
        let options = ["ModelFormat": "MLProgram", "MLComputeUnits": "CPUAndGPU", "AllowLowPrecisionAccumulationOnGPU": "0",
                       "ModelCacheDirectory": directory.appendingPathComponent("compiled").path]
        return try runtime.session(link, threads: 4, coreML: options,
                                   fixed: ["DynamicDimension.0": 1, "DynamicDimension.1": Int64(height), "DynamicDimension.2": Int64(width)])
    }

    private func compileLater(_ key: String, height: Int, width: Int) {
        lock.lock()
        guard !compiling.contains(key), !disabled else { lock.unlock(); return }
        compiling.insert(key)
        lock.unlock()
        queue.async { [self] in
            defer { lock.lock(); compiling.remove(key); lock.unlock() }
            do {
                let session = try make(key, height: height, width: width)
                // One run compiles the graph for the GPU (and writes it to the cache); check it actually works.
                var input = [Float](repeating: 0, count: 3 * height * width)
                _ = try session.run(&input, shape: [1, 3, Int64(height), Int64(width)])
                FileManager.default.createFile(atPath: folder(key).appendingPathComponent("ready").path, contents: nil)
                lock.lock(); keep(session, key); lock.unlock()
                prune()
            } catch {
                // Core ML is unavailable or failed on this Mac: stay on the CPU from now on.
                lock.lock(); disabled = true; lock.unlock()
                try? FileManager.default.removeItem(at: folder(key))
            }
        }
    }

    /// Call with the lock held.
    private func keep(_ session: OnnxRuntime.Session, _ key: String) {
        loaded[key] = session
        touch(key)
        while recent.count > maxLoaded { loaded[recent.removeFirst()] = nil }
        scheduleEviction()
    }
    /// Call with the lock held. Drops loaded Core ML GPU sessions after idle timeout; compiled models stay on disk.
    private func scheduleEviction() {
        evictWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let evicted = self.loaded
            self.loaded.removeAll()
            self.recent.removeAll()
            self.evictWorkItem = nil
            self.lock.unlock()
            _ = evicted
        }
        evictWorkItem = work
        queue.asyncAfter(deadline: .now() + idleTimeout, execute: work)
    }
    private func touch(_ key: String) {
        recent.removeAll { $0 == key }
        recent.append(key)
        let marker = folder(key).appendingPathComponent("ready")
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: marker.path)
    }

    /// Keeps only the most recently used compiled sizes on disk.
    private func prune() {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil) else { return }
        let dated = folders.map { url -> (URL, Date) in
            let date = (try? fm.attributesOfItem(atPath: url.appendingPathComponent("ready").path)[.modificationDate] as? Date) ?? .distantPast
            return (url, date)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in dated.dropFirst(maxOnDisk) {
            lock.lock(); let inUse = loaded[url.lastPathComponent] != nil; lock.unlock()
            if !inUse { try? fm.removeItem(at: url) }
        }
    }
}

// MARK: - Pixels

/// 8-bit BGR pixels, top row first (the layout OpenCV hands PaddleOCR).
struct Pixels {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) { self.width = width; self.height = height; self.pixels = pixels }

    /// Transparent areas become white, so dark text on a transparent background stays readable.
    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        self.width = width; self.height = height
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var bgr = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            bgr[i * 3] = rgba[i * 4 + 2]; bgr[i * 3 + 1] = rgba[i * 4 + 1]; bgr[i * 3 + 2] = rgba[i * 4]
        }
        pixels = bgr
    }

    func padded(width newWidth: Int, height newHeight: Int) -> Pixels {
        var out = [UInt8](repeating: 0, count: newWidth * newHeight * 3)
        for y in 0..<height { for x in 0..<width { for c in 0..<3 { out[(y * newWidth + x) * 3 + c] = pixels[(y * width + x) * 3 + c] } } }
        return Pixels(width: newWidth, height: newHeight, pixels: out)
    }

    /// Bilinear resize with pixel-center alignment (OpenCV INTER_LINEAR).
    func resized(width newWidth: Int, height newHeight: Int) -> Pixels {
        var out = [UInt8](repeating: 0, count: newWidth * newHeight * 3)
        let sx = Double(width) / Double(newWidth), sy = Double(height) / Double(newHeight)
        pixels.withUnsafeBufferPointer { src in
            for y in 0..<newHeight {
                let fy = max(0, (Double(y) + 0.5) * sy - 0.5)
                let y0 = min(height - 1, Int(fy)), y1 = min(height - 1, y0 + 1), wy = fy - Double(y0)
                for x in 0..<newWidth {
                    let fx = max(0, (Double(x) + 0.5) * sx - 0.5)
                    let x0 = min(width - 1, Int(fx)), x1 = min(width - 1, x0 + 1), wx = fx - Double(x0)
                    for c in 0..<3 {
                        let a = Double(src[(y0 * width + x0) * 3 + c]), b = Double(src[(y0 * width + x1) * 3 + c])
                        let d = Double(src[(y1 * width + x0) * 3 + c]), e = Double(src[(y1 * width + x1) * 3 + c])
                        let value = (a * (1 - wx) + b * wx) * (1 - wy) + (d * (1 - wx) + e * wx) * wy
                        out[(y * newWidth + x) * 3 + c] = UInt8(max(0, min(255, value.rounded())))
                    }
                }
            }
        }
        return Pixels(width: newWidth, height: newHeight, pixels: out)
    }

    /// Samples the image through `map` (output pixel → source point), bicubic, edges repeated (OpenCV BORDER_REPLICATE).
    func warped(width newWidth: Int, height newHeight: Int, map: Geometry.Homography) -> Pixels {
        var out = [UInt8](repeating: 0, count: newWidth * newHeight * 3)
        func weight(_ t: Double) -> Double {
            let a = -0.75, t = abs(t)
            if t <= 1 { return ((a + 2) * t - (a + 3)) * t * t + 1 }
            if t < 2 { return ((a * t - 5 * a) * t + 8 * a) * t - 4 * a }
            return 0
        }
        pixels.withUnsafeBufferPointer { src in
            for y in 0..<newHeight {
                for x in 0..<newWidth {
                    let p = map.apply(Point(Double(x), Double(y)))
                    let ix = Int(floor(p.x)), iy = Int(floor(p.y))
                    let fx = p.x - Double(ix), fy = p.y - Double(iy)
                    let wxs = (-1...2).map { weight(Double($0) - fx) }, wys = (-1...2).map { weight(Double($0) - fy) }
                    var sums = [0.0, 0.0, 0.0]
                    for (j, dy) in (-1...2).enumerated() {
                        let sy = min(height - 1, max(0, iy + dy))
                        for (i, dx) in (-1...2).enumerated() {
                            let sx = min(width - 1, max(0, ix + dx))
                            let w = wxs[i] * wys[j], base = (sy * width + sx) * 3
                            sums[0] += w * Double(src[base]); sums[1] += w * Double(src[base + 1]); sums[2] += w * Double(src[base + 2])
                        }
                    }
                    for c in 0..<3 { out[(y * newWidth + x) * 3 + c] = UInt8(max(0, min(255, sums[c].rounded()))) }
                }
            }
        }
        return Pixels(width: newWidth, height: newHeight, pixels: out)
    }

    /// numpy.rot90: a quarter turn counter-clockwise.
    func rotatedCounterClockwise() -> Pixels {
        var out = [UInt8](repeating: 0, count: pixels.count)
        for i in 0..<width {               // output row
            for j in 0..<height {          // output column
                for c in 0..<3 { out[(i * height + j) * 3 + c] = pixels[(j * width + (width - 1 - i)) * 3 + c] }
            }
        }
        return Pixels(width: height, height: width, pixels: out)
    }
}

// MARK: - Geometry

struct Point {
    var x: Double, y: Double
    init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    func distance(to other: Point) -> Double { hypot(x - other.x, y - other.y) }
}

enum Geometry {
    struct RotatedRect {
        var center: Point
        var u: Point          // unit vector along the first side
        var halfU: Double, halfV: Double
        var v: Point { Point(-u.y, u.x) }
        var corners: [Point] {
            [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)].map { a, b in
                Point(center.x + u.x * halfU * a + v.x * halfV * b, center.y + u.y * halfU * a + v.y * halfV * b)
            }
        }
        func expanded(by distance: Double) -> RotatedRect {
            RotatedRect(center: center, u: u, halfU: halfU + distance, halfV: halfV + distance)
        }
    }

    /// Andrew's monotone chain.
    static func convexHull(_ points: [Point]) -> [Point] {
        let sorted = points.sorted { ($0.x, $0.y) < ($1.x, $1.y) }
        guard sorted.count > 2 else { return sorted }
        func cross(_ o: Point, _ a: Point, _ b: Point) -> Double { (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x) }
        var lower: [Point] = [], upper: [Point] = []
        for p in sorted {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        for p in sorted.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// Smallest-area enclosing rectangle (rotating calipers over the hull's edges).
    static func minAreaRect(_ points: [Point]) -> RotatedRect {
        let hull = points.count > 3 ? convexHull(points) : points
        guard let first = hull.first else { return RotatedRect(center: Point(0, 0), u: Point(1, 0), halfU: 0, halfV: 0) }
        guard hull.count > 1 else { return RotatedRect(center: first, u: Point(1, 0), halfU: 0, halfV: 0) }
        var best: RotatedRect?
        var bestArea = Double.infinity
        for i in 0..<hull.count {
            let a = hull[i], b = hull[(i + 1) % hull.count]
            let length = a.distance(to: b)
            guard length > 0 else { continue }
            let u = Point((b.x - a.x) / length, (b.y - a.y) / length), v = Point(-u.y, u.x)
            var minU = Double.infinity, maxU = -Double.infinity, minV = Double.infinity, maxV = -Double.infinity
            for p in hull {
                let pu = p.x * u.x + p.y * u.y, pv = p.x * v.x + p.y * v.y
                minU = min(minU, pu); maxU = max(maxU, pu); minV = min(minV, pv); maxV = max(maxV, pv)
            }
            let area = (maxU - minU) * (maxV - minV)
            if area < bestArea {
                bestArea = area
                let cu = (minU + maxU) / 2, cv = (minV + maxV) / 2
                best = RotatedRect(center: Point(u.x * cu + v.x * cv, u.y * cu + v.y * cv), u: u, halfU: (maxU - minU) / 2, halfV: (maxV - minV) / 2)
            }
        }
        return best ?? RotatedRect(center: first, u: Point(1, 0), halfU: 0, halfV: 0)
    }

    /// PaddleOCR's get_mini_boxes: corners ordered top-left, top-right, bottom-right, bottom-left, plus the shorter side.
    static func miniBox(_ corners: [Point]) -> ([Point], Double) {
        let p = corners.sorted { $0.x < $1.x }
        let (a, d) = p[1].y > p[0].y ? (0, 1) : (1, 0)
        let (b, c) = p[3].y > p[2].y ? (2, 3) : (3, 2)
        let box = [p[a], p[b], p[c], p[d]]
        let side = min(box[0].distance(to: box[1]), box[1].distance(to: box[2]))
        return (box, side)
    }

    static func area(_ polygon: [Point]) -> Double {
        var sum = 0.0
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) / 2
    }

    static func perimeter(_ polygon: [Point]) -> Double {
        polygon.indices.reduce(0) { $0 + polygon[$1].distance(to: polygon[($1 + 1) % polygon.count]) }
    }

    /// Inside or on the edge of a convex polygon.
    static func contains(_ polygon: [Point], _ point: Point) -> Bool {
        var sign = 0.0
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if abs(cross) < 1e-9 { continue }
            if sign == 0 { sign = cross } else if (cross > 0) != (sign > 0) { return false }
        }
        return true
    }

    /// A 3×3 projective map.
    struct Homography {
        var m: [Double]
        func apply(_ p: Point) -> Point {
            let w = m[6] * p.x + m[7] * p.y + m[8]
            return Point((m[0] * p.x + m[1] * p.y + m[2]) / w, (m[3] * p.x + m[4] * p.y + m[5]) / w)
        }
    }

    /// The projective map taking each `source` corner to the matching `target` corner (OpenCV getPerspectiveTransform).
    static func homography(from source: [Point], to target: [Point]) -> Homography? {
        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let (x, y, u, v) = (source[i].x, source[i].y, target[i].x, target[i].y)
            a[i * 2] = [x, y, 1, 0, 0, 0, -x * u, -y * u, u]
            a[i * 2 + 1] = [0, 0, 0, x, y, 1, -x * v, -y * v, v]
        }
        // Gaussian elimination with partial pivoting on the 8×8 system.
        for col in 0..<8 {
            guard let pivot = (col..<8).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[pivot][col]) > 1e-12 else { return nil }
            a.swapAt(col, pivot)
            for row in 0..<8 where row != col {
                let factor = a[row][col] / a[col][col]
                if factor == 0 { continue }
                for k in col..<9 { a[row][k] -= factor * a[col][k] }
            }
        }
        var h = (0..<8).map { a[$0][8] / a[$0][$0] }
        h.append(1)
        return Homography(m: h)
    }
}
