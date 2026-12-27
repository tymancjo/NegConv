import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import simd

/// Second copy of a positive's linear decode for the smart Shadows slider: noise removed and most
/// of the stray light subtracted. The tone stage fades it in only where shadows are lifted.
///
/// It depends on the decode alone, not on any slider, so it is rendered to memory once and moving
/// a slider costs no more than one extra texture.
///
/// Method: a Laplacian pyramid of luminance and two colour differences. In every level the detail
/// is scaled by a Wiener gain, 1 − t·σ² / (local mean of detail²), so wood grain that stands out
/// of the noise stays and pure noise goes. σ² = a + b · signal (read + shot noise) is measured on
/// the finest level, where noise dominates; how it falls towards the coarser levels is fixed.
/// Guessing it per level instead would take faint, large texture in the dark for noise.
enum ShadowCleaner {
    /// Noise σ per level relative to the finest, measured in dark flat areas of Apple's decode.
    private static let fullFalloff: [Float] = [1, 0.71, 0.41, 0.21, 0.10, 0.05]
    /// The same for a scaled decode (preview), whose noise is close to white.
    private static let scaledFalloff: [Float] = [1, 0.47, 0.23, 0.12, 0.06, 0.03]
    /// t for luminance and colour. Colour blotches are uglier than softened colour detail.
    private static let strength = SIMD2<Float>(1.15, 3.2)
    /// Share of the darkest level in the frame that is removed as stray light (lens flare, haze).
    /// On every shadow it lies like a coloured fog, which a strong lift turns into flat grey-blue.
    private static let veilShare: Float = 0.65
    /// … but never more than this luminance, so real mist in a bright picture isn't touched.
    private static let veilLimit: Float = 0.001

    struct Measurement {
        /// Noise variance of (luma, r − g, b − g) on the finest level: a + b · luma.
        var a = SIMD3<Float>(repeating: 1e-8)
        var b = SIMD3<Float>(repeating: 1e-6)
        /// Stray light to subtract, linear RGB.
        var veil = SIMD3<Float>()
    }

    /// `image`: a linear decode with its origin at (0, 0), rendered to memory. `scale` = decode
    /// scale (1 = full resolution). `bitmap`: its pixels, if at hand; saves a copy.
    /// `iso`: of the photo, for the noise it can be expected to have. nil if it can't be rendered.
    static func clean(_ image: CIImage, bitmap: CGImage? = nil, scale: CGFloat, iso: Float) -> CIImage? {
        let e = image.extent
        guard e.width >= 64, e.height >= 64, !e.isInfinite,
              let cg = bitmap ?? RenderEngine.previewContext.createCGImage(
                image, from: e, format: .RGBAh, colorSpace: RenderEngine.workingSpace, deferred: false),
              let m = measure(cg, full: scale > 0.75, iso: iso),
              let out = filtered(image, m, falloff: scale > 0.75 ? fullFalloff : scaledFalloff),
              let frozen = RenderEngine.previewContext.createCGImage(
                out, from: e, format: .RGBAh, colorSpace: RenderEngine.workingSpace, deferred: false)
        else { return nil }
        return CIImage(cgImage: frozen, options: [.colorSpace: RenderEngine.workingSpace])
    }

    // MARK: - Pyramid

    static func filtered(_ image: CIImage, _ m: Measurement, falloff: [Float]) -> CIImage? {
        func v3(_ v: SIMD3<Float>) -> CIVector { CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z)) }
        func half(_ r: CGRect) -> CGRect {
            CGRect(x: 0, y: 0, width: (r.width / 2).rounded(.up), height: (r.height / 2).rounded(.up))
        }
        func scaled(_ r: CGRect, _ s: CGFloat, pad: CGFloat) -> CGRect {
            CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s)
                .insetBy(dx: -pad, dy: -pad).integral
        }
        func down(_ x: CIImage) -> CIImage? {
            Kernels.shadowDown.apply(extent: half(x.extent), roiCallback: { _, r in scaled(r, 2, pad: 2) },
                                     arguments: [x.clampedToExtent()])
        }

        guard let first = Kernels.shadowSplit.apply(extent: image.extent, arguments: [image]) else { return nil }
        var levels = [first]
        for _ in falloff {
            guard let last = levels.last, let d = down(last) else { return nil }
            levels.append(d.insertingIntermediate(cache: true))
        }
        guard var out = levels.last else { return nil }
        for (i, f) in falloff.enumerated().reversed() {
            let x = levels[i], coarse = levels[i + 1]
            let a = v3(m.a * f * f), b = v3(m.b * f * f)
            // Local mean of detail² / σ², at a quarter of this level's size.
            guard let p = Kernels.shadowPower.apply(
                    extent: half(x.extent),
                    roiCallback: { index, r in index == 0 ? scaled(r, 2, pad: 2) : r.insetBy(dx: -3, dy: -3) },
                    arguments: [x.clampedToExtent(), coarse.clampedToExtent(), a, b]),
                  let power = down(p),
                  let c = Kernels.shadowShrink.apply(
                    extent: x.extent,
                    roiCallback: { index, r in
                        index == 0 ? r : scaled(r, index == 3 ? 0.25 : 0.5, pad: 3)
                    },
                    arguments: [x, coarse.clampedToExtent(), out.clampedToExtent(), power.clampedToExtent(),
                                CIVector(x: CGFloat(strength.x), y: CGFloat(strength.y))])
            else { return nil }
            out = c.insertingIntermediate(cache: true)
        }
        return Kernels.shadowJoin.apply(extent: image.extent, arguments: [out, image, v3(m.veil)])
    }

    // MARK: - Measuring

    /// Typical noise at an ISO: measured on a D810 at ISO 200. Read noise variance (in units of
    /// the clipping level) goes with ISO², shot noise with ISO.
    static func expectedNoise(full: Bool, iso: Float) -> Measurement {
        let s = min(max(iso, 50), 102_400) / 200, k: Float = full ? 1.65 : 1
        return Measurement(a: SIMD3(4.6e-9, 1.2e-7, 9e-8) * s * s * k, b: SIMD3(4.8e-6, 1.1e-4, 1.0e-4) * s * k)
    }

    /// ISO of a RAW file, or of a panorama's reference frame; 200 if it isn't recorded.
    static func iso(of url: URL) -> Float {
        guard let src = CGImageSourceCreateWithURL(Panorama.metadataSource(url) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.floatValue, iso > 0
        else { return 200 }
        return iso
    }

    /// Noise and stray light from a grid of small tiles, read straight from the decode's memory.
    static func measure(_ cg: CGImage, full: Bool, iso: Float) -> Measurement? {
        guard cg.bitsPerComponent == 16, cg.bitsPerPixel == 64, let data = cg.dataProvider?.data as Data?
        else { return nil }
        return data.withUnsafeBytes { raw in
            raw.baseAddress.flatMap { measure($0, width: cg.width, height: cg.height, stride: cg.bytesPerRow,
                                            expected: expectedNoise(full: full, iso: iso)) }
        }
    }

    /// Exact value of a half float from its bits. Swift's `Float16` doesn't exist on Intel Macs.
    @inline(__always)
    static func float(_ half: UInt16) -> Float {
        let sign = UInt32(half & 0x8000) << 16, rest = UInt32(half & 0x7FFF)
        if rest >= 0x7C00 { return Float(bitPattern: sign | 0x7F80_0000 | (rest & 0x3FF) << 13) }   // ∞, NaN
        // Exponent and mantissa moved into place; 2^112 corrects the bias, denormals included.
        let magnitude = Float(bitPattern: rest << 13) * 0x1p112
        return Float(bitPattern: sign | magnitude.bitPattern)
    }

    /// `bytes`: half-float RGBA rows.
    private static func measure(_ bytes: UnsafeRawPointer, width w: Int, height h: Int, stride: Int,
                                expected: Measurement) -> Measurement? {
        /// (luma, r − g, b − g); nil outside the picture (corners of a panorama).
        func pixel(_ x: Int, _ y: Int) -> SIMD3<Float>? {
            let p = (bytes + y * stride + x * 8).assumingMemoryBound(to: UInt16.self)
            guard float(p[3]) > 0.99 else { return nil }
            let r = float(p[0]), g = float(p[1]), b = float(p[2])
            return SIMD3(0.25 * r + 0.5 * g + 0.25 * b, r - g, b - g)
        }

        let n = 36                                  // tile: 36 px, the outer 2 only feed the filter
        let area = max(n, max(w, h) / 64)           // area whose mean counts for the stray light
        let step = max(1, area / n)
        let columns = 24, rows = 16
        guard w > area + 2, h > area + 2 else { return nil }
        var tiles: [(mean: SIMD3<Float>, variance: SIMD3<Float>)] = []
        var t = [SIMD3<Float>](repeating: .zero, count: n * n)
        for j in 0..<rows {
            tile: for i in 0..<columns {
                let x0 = (w - area - 1) * i / (columns - 1), y0 = (h - area - 1) * j / (rows - 1)
                var mean = SIMD3<Float>()
                for y in 0..<n {
                    for x in 0..<n {
                        guard let near = pixel(x0 + x, y0 + y), let far = pixel(x0 + x * step, y0 + y * step)
                        else { continue tile }
                        t[y * n + x] = near
                        mean += far
                    }
                }
                tiles.append((mean / Float(n * n), detailVariance(t, n)))
            }
        }
        guard tiles.count >= 24 else { return nil }
        tiles.sort { $0.mean.x < $1.mean.x }

        func quantile(_ v: [Float], _ q: Float) -> Float {
            let s = v.sorted()
            return s.isEmpty ? 0 : s[min(s.count - 1, Int(Float(s.count) * q))]
        }
        // Texture only ever adds variance, so the noise is the low end of what the tiles show.
        var m = Measurement()
        let dark = tiles.prefix(max(tiles.count / 4, 8))
        let bright = tiles.suffix(tiles.count / 2)
        // Foliage or gravel all over the frame leaves no flat tile, and its texture would be taken
        // for noise and smoothed away: far more than the ISO explains isn't noise.
        func plausible(_ v: Float, _ typical: Float) -> Float {
            v > 2.5 * typical ? 1.3 * typical : max(v, 0.25 * typical)
        }
        for c in 0..<3 {
            var a = expected.a[c], b = expected.b[c]
            for _ in 0..<4 {
                a = plausible(quantile(dark.map { $0.variance[c] - b * max($0.mean.x, 0) }, 0.3), expected.a[c])
                b = plausible(quantile(bright.map { ($0.variance[c] - a) / max($0.mean.x, 1e-5) }, 0.15), expected.b[c])
            }
            m.a[c] = a
            m.b[c] = b
        }

        let darkest = tiles.prefix(max(tiles.count / 40, 4))
        let v = darkest.reduce(SIMD3<Float>()) { $0 + $1.mean } / Float(darkest.count)
        let g = v.x - 0.25 * (v.y + v.z)
        var veil = simd_max(SIMD3(g + v.y, g, g + v.z), SIMD3<Float>()) * veilShare
        let y = simd_dot(veil, SIMD3<Float>(0.2126, 0.7152, 0.0722))
        if y > veilLimit { veil *= veilLimit / y }
        m.veil = veil
        return m
    }

    /// Variance of the finest pyramid level over a tile: x − up(down(x)) with the kernels' filters.
    private static func detailVariance(_ t: [SIMD3<Float>], _ n: Int) -> SIMD3<Float> {
        let k = n / 2
        func coarse(_ line: (Int) -> SIMD3<Float>) -> [SIMD3<Float>] {
            (0..<k).map { i in
                let p = 2 * i
                return (line(max(p - 1, 0)) + 3 * line(p) + 3 * line(p + 1) + line(min(p + 2, n - 1))) / 8
            }
        }
        func fine(_ c: (Int) -> SIMD3<Float>, _ p: Int) -> SIMD3<Float> {
            let i = p / 2, near = p % 2 == 0 ? i - 1 : i + 1, far = p % 2 == 0 ? i + 1 : i - 1
            return 0.375 * c(min(max(near, 0), k - 1)) + 0.5 * c(i) + 0.125 * c(min(max(far, 0), k - 1))
        }
        let rows = (0..<n).map { y in coarse { t[y * n + $0] } }                 // n rows of k
        let columns = (0..<k).map { x in coarse { rows[$0][x] } }               // k columns of k
        var sum = SIMD3<Float>(), count: Float = 0
        for y in 2..<(n - 2) {
            let line = (0..<k).map { x in fine({ columns[x][$0] }, y) }
            for x in 2..<(n - 2) {
                let d = t[y * n + x] - fine({ line[$0] }, x)
                sum += d * d
                count += 1
            }
        }
        return sum / count
    }
}
