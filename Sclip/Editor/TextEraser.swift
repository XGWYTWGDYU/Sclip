import CoreGraphics
import Foundation

/// Model-free, sub-millisecond region eraser: fills the exact user-drawn box using its
/// 4 exterior edges with directional consistency weighting.
///
/// - Solid backgrounds: fills uniformly with the surrounding color.
/// - Horizontal split (e.g. box straddling a header + body or striped rows): left/right edges match per row,
///   so horizontal interpolation dominates and preserves the exact horizontal seam.
/// - Vertical split (e.g. box straddling a sidebar + main pane): top/bottom edges match per column,
///   so vertical interpolation dominates and preserves the exact vertical seam.
/// - Gradients and uneven backgrounds: smoothly blends all 4 edges with zero visible border seam.
enum TextEraser {
    /// Produces the cleaned patch for `rect` (image pixels, bottom-left origin) in < 2ms.
    static func patch(from base: CGImage, rect: CGRect) async -> (CGImage, CGRect)? {
        let bounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let region = rect.intersection(bounds).integral
        guard region.width >= 4, region.height >= 4 else { return nil }

        // Top-left pixel coordinates of the dragged region inside `base`.
        let rx = Int(region.minX)
        let ry = base.height - Int(region.maxY)
        let rw = Int(region.width)
        let rh = Int(region.height)

        let band = 3
        let ex0 = max(0, rx - band)
        let ey0 = max(0, ry - band)
        let ex1 = min(base.width, rx + rw + band)
        let ey1 = min(base.height, ry + rh + band)
        let cropRect = CGRect(x: ex0, y: ey0, width: ex1 - ex0, height: ey1 - ey0)
        guard let expanded = base.cropping(to: cropRect) else { return nil }

        let insetLeft = rx - ex0
        let insetTop = ry - ey0
        let insetRight = ex1 - (rx + rw)
        let insetBottom = ey1 - (ry + rh)

        return await Task.detached(priority: .userInitiated) { () -> (CGImage, CGRect)? in
            guard let source = RGBA(expanded) else { return nil }
            guard let filled = fill(
                source: source,
                rx: insetLeft, ry: insetTop, rw: rw, rh: rh,
                hasLeft: insetLeft > 0, hasRight: insetRight > 0,
                hasTop: insetTop > 0, hasBottom: insetBottom > 0
            ) else { return nil }
            return (filled, region)
        }.value
    }

    private struct RGBA {
        let width: Int, height: Int
        var pixels: [UInt8]
        typealias Color = (r: Double, g: Double, b: Double, a: Double)

        init?(_ image: CGImage) {
            width = image.width; height = image.height
            pixels = [UInt8](repeating: 0, count: width * height * 4)
            let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(
                    data: buf.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard ok else { return nil }
        }

        func color(_ x: Int, _ y: Int) -> Color {
            let cx = min(width - 1, max(0, x))
            let cy = min(height - 1, max(0, y))
            let i = (cy * width + cx) * 4
            return (Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2]), Double(pixels[i + 3]))
        }

        /// Median of up to 3 exterior pixels perpendicular to the boundary — resists 1px borders or anti-aliased noise.
        func sampleMedian(_ coords: [(Int, Int)]) -> Color {
            guard !coords.isEmpty else { return (255, 255, 255, 255) }
            if coords.count == 1 { return color(coords[0].0, coords[0].1) }
            let samples = coords.map { color($0.0, $0.1) }
            func med(_ vals: [Double]) -> Double {
                let s = vals.sorted()
                return s[s.count / 2]
            }
            return (med(samples.map(\.r)), med(samples.map(\.g)), med(samples.map(\.b)), med(samples.map(\.a)))
        }

        static func distanceSq(_ a: Color, _ b: Color) -> Double {
            let dr = a.r - b.r, dg = a.g - b.g, db = a.b - b.b, da = a.a - b.a
            return dr * dr + dg * dg + db * db + da * da
        }

        static func mix(_ a: Color, _ b: Color, _ t: Double) -> Color {
            let s = 1.0 - t
            return (a.r * s + b.r * t, a.g * s + b.g * t, a.b * s + b.b * t, a.a * s + b.a * t)
        }
    }

    private static func fill(
        source: RGBA,
        rx: Int, ry: Int, rw: Int, rh: Int,
        hasLeft: Bool, hasRight: Bool, hasTop: Bool, hasBottom: Bool
    ) -> CGImage? {
        // Sample clean 1D exterior profiles along all 4 sides of the dragged box.
        var leftEdge = [RGBA.Color](repeating: (0, 0, 0, 0), count: rh)
        var rightEdge = [RGBA.Color](repeating: (0, 0, 0, 0), count: rh)
        var topEdge = [RGBA.Color](repeating: (0, 0, 0, 0), count: rw)
        var bottomEdge = [RGBA.Color](repeating: (0, 0, 0, 0), count: rw)

        for y in 0..<rh {
            let sy = ry + y
            if hasLeft {
                let pts = (max(0, rx - 3)..<rx).map { ($0, sy) }
                leftEdge[y] = source.sampleMedian(pts)
            }
            if hasRight {
                let pts = ((rx + rw)..<min(source.width, rx + rw + 3)).map { ($0, sy) }
                rightEdge[y] = source.sampleMedian(pts)
            }
            if !hasLeft && hasRight { leftEdge[y] = rightEdge[y] }
            if !hasRight && hasLeft { rightEdge[y] = leftEdge[y] }
        }

        for x in 0..<rw {
            let sx = rx + x
            if hasTop {
                let pts = (max(0, ry - 3)..<ry).map { (sx, $0) }
                topEdge[x] = source.sampleMedian(pts)
            }
            if hasBottom {
                let pts = ((ry + rh)..<min(source.height, ry + rh + 3)).map { (sx, $0) }
                bottomEdge[x] = source.sampleMedian(pts)
            }
            if !hasTop && hasBottom { topEdge[x] = bottomEdge[x] }
            if !hasBottom && hasTop { bottomEdge[x] = topEdge[x] }
        }

        let canHorizontal = hasLeft || hasRight
        let canVertical = hasTop || hasBottom
        guard canHorizontal || canVertical else { return nil }

        var out = [UInt8](repeating: 0, count: rw * rh * 4)
        let invW = rw > 1 ? 1.0 / Double(rw - 1) : 0.0
        let invH = rh > 1 ? 1.0 / Double(rh - 1) : 0.0

        for y in 0..<rh {
            let v = Double(y) * invH
            let lColor = leftEdge[y]
            let rColor = rightEdge[y]
            let dH = RGBA.distanceSq(lColor, rColor)
            // High consistency when left & right match (e.g. solid bg or horizontal split across two backgrounds).
            let baseWH = canHorizontal ? 1.0 / (dH + 24.0) : 0.0
            let distV = min(v, 1.0 - v)

            for x in 0..<rw {
                let u = Double(x) * invW
                let tColor = topEdge[x]
                let bColor = bottomEdge[x]
                let dV = RGBA.distanceSq(tColor, bColor)
                // High consistency when top & bottom match (e.g. vertical split like sidebar + main area).
                let baseWV = canVertical ? 1.0 / (dV + 24.0) : 0.0
                let distH = min(u, 1.0 - u)

                // Proximity boost ensures corners and 2D gradients transition seamlessly into every touched edge.
                let wH = baseWH * (1.0 / (distH + 0.12))
                let wV = baseWV * (1.0 / (distV + 0.12))
                let sum = wH + wV

                let c: RGBA.Color
                if sum > 0 {
                    let hColor = RGBA.mix(lColor, rColor, u)
                    let vColor = RGBA.mix(tColor, bColor, v)
                    c = RGBA.mix(vColor, hColor, wH / sum)
                } else {
                    c = lColor
                }

                let idx = (y * rw + x) * 4
                out[idx] = UInt8(clamping: Int(c.r.rounded()))
                out[idx + 1] = UInt8(clamping: Int(c.g.rounded()))
                out[idx + 2] = UInt8(clamping: Int(c.b.rounded()))
                out[idx + 3] = UInt8(clamping: Int(c.a.rounded()))
            }
        }

        return out.withUnsafeMutableBytes { buf in
            CGContext(
                data: buf.baseAddress, width: rw, height: rh,
                bitsPerComponent: 8, bytesPerRow: rw * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage()
        }
    }
}
