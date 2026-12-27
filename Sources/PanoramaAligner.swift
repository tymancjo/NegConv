import Accelerate
import CoreImage
import Foundation
import simd

/// Finds how overlapping frames of a scene fit together. Made for shift-lens panoramas, where the
/// frames are almost pure translations of each other; small rotations and perspective are fine too.
///
///   1. coarse: brute-force correlation of tiny (115 px) copies over every offset with enough
///      overlap, refined on 230 and 460 px copies. Contrast is normalised locally, so exposure,
///      vignetting and dark foregrounds don't matter;
///   2. fine: small patches of the overlap are matched to a fraction of a pixel, first on 1840 px,
///      then on 3680 px copies;
///   3. a homography is fitted to the matches (RANSAC, then least squares on the inliers).
///
/// Coordinates: units of the frame WIDTH, y-up, origin at the frame's lower left corner.
enum PanoramaAligner {

    struct Pair {
        /// Maps frame b's coordinates to frame a's.
        var bToA: simd_double3x3
        var inliers: Int
        /// The matches didn't support a full homography; only a translation was fitted.
        var weak: Bool
    }

    /// One frame prepared for matching: log2 luminance at several sizes, top row first.
    struct Frame {
        fileprivate var levels: [Plane]        // 3680, 1840 px wide
        fileprivate var small: [Plane]         // 460, 230, 115 px wide, locally normalised
        fileprivate var luminance: Plane       // linear, 460 px wide, for the exposure match
    }

    fileprivate struct Plane {
        var w: Int, h: Int
        var v: [Float]
    }

    static let workingWidth: CGFloat = 3680

    // MARK: Preparation

    static func prepare(_ image: CIImage) -> Frame {
        let e = image.extent.integral
        let w = Int(e.width), h = Int(e.height)
        var rgba = [Float](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes {
            RenderEngine.previewContext.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: e,
                                               format: .RGBAf, colorSpace: RenderEngine.workingSpace)
        }
        var lum = [Float](repeating: 0, count: w * h)
        rgba.withUnsafeBufferPointer { p in
            for (c, k) in [Float(0.2126), 0.7152, 0.0722].enumerated() {
                var k = k
                vDSP_vsma(p.baseAddress! + c, 4, &k, lum, 1, &lum, 1, vDSP_Length(w * h))
            }
        }
        let full = Plane(w: w, h: h, v: lum)
        func size(_ width: Int) -> Plane { scaled(full, width: min(width, w)) }
        return Frame(levels: [log2(full), log2(size(w / 2))],
                     small: [normalised(log2(size(460)), radius: 8), normalised(log2(size(230)), radius: 8),
                             normalised(log2(size(115)), radius: 6)],
                     luminance: size(460))
    }

    private static func scaled(_ p: Plane, width: Int) -> Plane {
        guard width != p.w else { return p }
        let height = max(1, Int((Double(p.h) * Double(width) / Double(p.w)).rounded()))
        var out = [Float](repeating: 0, count: width * height)
        var src = p.v
        src.withUnsafeMutableBytes { s in
            out.withUnsafeMutableBytes { d in
                var a = vImage_Buffer(data: s.baseAddress!, height: vImagePixelCount(p.h), width: vImagePixelCount(p.w), rowBytes: p.w * 4)
                var b = vImage_Buffer(data: d.baseAddress!, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
                vImageScale_PlanarF(&a, &b, nil, vImage_Flags(kvImageEdgeExtend))
            }
        }
        return Plane(w: width, h: height, v: out)
    }

    private static func log2(_ p: Plane) -> Plane {
        var floor: Float = 2e-4, n = Int32(p.v.count)
        var t = p.v
        vDSP_vthr(p.v, 1, &floor, &t, 1, vDSP_Length(t.count))
        var out = t
        vvlog2f(&out, t, &n)
        return Plane(w: p.w, h: p.h, v: out)
    }

    /// (x − local mean) / local standard deviation, over a (2r + 1)² box.
    private static func normalised(_ p: Plane, radius r: Int) -> Plane {
        let w = p.w, h = p.h
        var s1 = [Double](repeating: 0, count: (w + 1) * (h + 1)), s2 = s1
        for y in 0..<h {
            var a = 0.0, b = 0.0
            for x in 0..<w {
                let v = Double(p.v[y * w + x])
                a += v; b += v * v
                s1[(y + 1) * (w + 1) + x + 1] = s1[y * (w + 1) + x + 1] + a
                s2[(y + 1) * (w + 1) + x + 1] = s2[y * (w + 1) + x + 1] + b
            }
        }
        var out = p
        for y in 0..<h {
            let y0 = max(0, y - r) * (w + 1), y1 = min(h, y + r + 1) * (w + 1)
            for x in 0..<w {
                let x0 = max(0, x - r), x1 = min(w, x + r + 1)
                let n = Double((x1 - x0) * (y1 - y0) / (w + 1))
                let m = (s1[y1 + x1] - s1[y1 + x0] - s1[y0 + x1] + s1[y0 + x0]) / n
                let q = (s2[y1 + x1] - s2[y1 + x0] - s2[y0 + x1] + s2[y0 + x0]) / n
                out.v[y * w + x] = Float((Double(p.v[y * w + x]) - m) / (max(q - m * m, 0) + 0.0025).squareRoot())
            }
        }
        return out
    }

    // MARK: Pair matching

    /// How frame b lies on frame a, or nil when they don't overlap recognisably.
    static func match(_ a: Frame, _ b: Frame) -> Pair? {
        guard let (dx, dy) = coarseOffset(a, b) else { return nil }
        // Offset from 460 px copies → a first guess in width units (y flips: bitmaps are top-down).
        let u = 1 / Double(a.small[0].w)
        let guess = translation(Double(dx) * u, -Double(dy) * u)
        let first = patches(a.levels[1], b.levels[1], guess: guess, search: 9, step: 48)
        guard let rough = fit(first, tolerance: 1.0 / Double(a.levels[1].w)) else { return nil }
        guard !rough.weak else { return rough }
        let second = patches(a.levels[0], b.levels[0], guess: rough.bToA, search: 4, step: 80)
        if let fine = fit(second, tolerance: 1.5 / Double(a.levels[0].w)), !fine.weak { return fine }
        return rough
    }

    /// b(x) matches a(x + d): normalised correlation over the overlap.
    private static func correlation(_ a: Plane, _ b: Plane, _ dx: Int, _ dy: Int) -> Float {
        let x0 = max(0, -dx), x1 = min(b.w, a.w - dx), y0 = max(0, -dy), y1 = min(b.h, a.h - dy)
        guard x1 - x0 > 3, y1 - y0 > 3, (x1 - x0) * (y1 - y0) * 100 >= 12 * b.w * b.h else { return -1 }
        let n = vDSP_Length(x1 - x0)
        var pq: Float = 0, pp: Float = 0, qq: Float = 0, t: Float = 0
        a.v.withUnsafeBufferPointer { pa in
            b.v.withUnsafeBufferPointer { pb in
                for y in y0..<y1 {
                    let p = pa.baseAddress! + (y + dy) * a.w + x0 + dx, q = pb.baseAddress! + y * b.w + x0
                    vDSP_dotpr(p, 1, q, 1, &t, n); pq += t
                    vDSP_svesq(p, 1, &t, n); pp += t
                    vDSP_svesq(q, 1, &t, n); qq += t
                }
            }
        }
        return pq / (pp * qq + 1e-9).squareRoot()
    }

    private static func coarseOffset(_ a: Frame, _ b: Frame) -> (Int, Int)? {
        guard zip(a.small, b.small).allSatisfy({ $0.w == $1.w && $0.h == $1.h }) else { return nil }
        let A = a.small[2], B = b.small[2]
        let mx = A.w * 88 / 100, my = A.h * 88 / 100
        // One best offset per row of offsets, in parallel.
        var rows = [(Float, Int, Int)](repeating: (-1, 0, 0), count: 2 * my + 1)
        rows.withUnsafeMutableBufferPointer { out in
            nonisolated(unsafe) let out = out
            DispatchQueue.concurrentPerform(iterations: out.count) { r in
                let dy = r - my
                var best: (Float, Int, Int) = (-1, 0, dy)
                for dx in -mx...mx {
                    let c = correlation(A, B, dx, dy)
                    if c > best.0 { best = (c, dx, dy) }
                }
                out[r] = best
            }
        }
        guard var best = rows.max(by: { $0.0 < $1.0 }), best.0 > 0.3 else { return nil }
        for level in [1, 0] {
            let P = a.small[level], Q = b.small[level]
            let cx = best.1 * 2, cy = best.2 * 2
            best = (-1, cx, cy)
            for j in -2...2 { for i in -2...2 {
                let c = correlation(P, Q, cx + i, cy + j)
                if c > best.0 { best = (c, cx + i, cy + j) }
            } }
        }
        return best.0 > 0.15 ? (best.1, best.2) : nil
    }

    private struct Match { var a: SIMD2<Double>, b: SIMD2<Double> }

    /// Patches of b (25 px) looked up in a around where `guess` puts them, ± `search` px.
    private static func patches(_ a: Plane, _ b: Plane, guess: simd_double3x3, search R: Int, step: Int) -> [Match] {
        let P = 12, side = 2 * P + 1, n = Float(side * side)
        let W = Double(b.w), H = Double(b.h)
        func toUnits(_ x: Double, _ y: Double) -> SIMD2<Double> { SIMD2((x + 0.5) / W, (H - y - 0.5) / W) }
        var spots: [(Int, Int, Int, Int)] = []
        for y in stride(from: P, to: b.h - P, by: step) {
            for x in stride(from: P, to: b.w - P, by: step) {
                let q = apply(guess, toUnits(Double(x), Double(y)))
                let X = Int((q.x * W - 0.5).rounded()), Y = Int((H - q.y * W - 0.5).rounded())
                if X >= P + R, X < a.w - P - R, Y >= P + R, Y < a.h - P - R { spots.append((x, y, X, Y)) }
            }
        }
        var found = [Match?](repeating: nil, count: spots.count)
        found.withUnsafeMutableBufferPointer { out in
            nonisolated(unsafe) let out = out
            DispatchQueue.concurrentPerform(iterations: spots.count) { k in
                let (x, y, X, Y) = spots[k]
                var t = [Float](repeating: 0, count: side * side)
                for j in 0..<side {
                    let r = (y - P + j) * b.w + x - P
                    t.replaceSubrange(j * side..<(j + 1) * side, with: b.v[r..<r + side])
                }
                var mean: Float = 0, energy: Float = 0
                vDSP_meanv(t, 1, &mean, vDSP_Length(t.count))
                var minus = -mean
                vDSP_vsadd(t, 1, &minus, &t, 1, vDSP_Length(t.count))
                vDSP_svesq(t, 1, &energy, vDSP_Length(t.count))
                guard energy / n > 0.0036 else { return }            // flat: sky, deep shadow
                let S = 2 * R + 1
                var score = [Float](repeating: -1, count: S * S)
                a.v.withUnsafeBufferPointer { pa in
                    t.withUnsafeBufferPointer { pt in
                        for j in 0..<S { for i in 0..<S {
                            var dot: Float = 0, sum: Float = 0, sq: Float = 0, u: Float = 0
                            for l in 0..<side {
                                let p = pa.baseAddress! + (Y - R + j - P + l) * a.w + X - R + i - P
                                vDSP_dotpr(p, 1, pt.baseAddress! + l * side, 1, &u, vDSP_Length(side)); dot += u
                                vDSP_sve(p, 1, &u, vDSP_Length(side)); sum += u
                                vDSP_svesq(p, 1, &u, vDSP_Length(side)); sq += u
                            }
                            score[j * S + i] = dot / (max(sq - sum * sum / n, 1e-9) * energy).squareRoot()
                        } }
                    }
                }
                guard let m = score.indices.max(by: { score[$0] < score[$1] }), score[m] > 0.85 else { return }
                let i = m % S, j = m / S
                guard i > 0, i < S - 1, j > 0, j < S - 1 else { return }
                func vertex(_ l: Float, _ c: Float, _ r: Float) -> Double {     // parabola through three
                    let d = l - 2 * c + r
                    return d < 0 ? Double((l - r) / (2 * d)) : 0
                }
                let ax = Double(X - R + i) + vertex(score[m - 1], score[m], score[m + 1])
                let ay = Double(Y - R + j) + vertex(score[m - S], score[m], score[m + S])
                out[k] = Match(a: toUnits(ax, ay), b: toUnits(Double(x), Double(y)))
            }
        }
        return found.compactMap { $0 }
    }

    // MARK: Fitting

    private static func fit(_ m: [Match], tolerance: Double) -> Pair? {
        guard m.count >= 12 else { return nil }
        func inliers(_ H: simd_double3x3, _ tol: Double) -> [Match] {
            m.filter { simd_distance(apply(H, $0.b), $0.a) < tol }
        }
        var rng = SystemRandomNumberGenerator()
        var best: [Match] = []
        for _ in 0..<300 {
            let four = (0..<4).map { _ in m[Int.random(in: 0..<m.count, using: &rng)] }
            guard let H = homography(four) else { continue }
            let k = inliers(H, tolerance)
            if k.count > best.count { best = k }
        }
        if best.count >= 12, var H = homography(best) {
            for _ in 0..<4 {
                let k = inliers(H, tolerance)
                guard k.count >= 12, let better = homography(k) else { break }
                best = k; H = better
            }
            // Shift frames barely deform. A strong deformation is only believed with many matches.
            if best.count * 2 >= m.count, best.count >= 60 || deformation(H) < 0.015 {
                return Pair(bToA: H, inliers: best.count, weak: false)
            }
        }
        // Translation only: the offset most matches agree on.
        let d = m.map { $0.a - $0.b }
        let tol = tolerance * 4
        var top: [SIMD2<Double>] = []
        for c in d {
            let near = d.filter { simd_distance($0, c) < tol }
            if near.count > top.count { top = near }
        }
        guard top.count >= 15, top.count * 3 >= m.count else { return nil }
        let t = top.reduce(SIMD2<Double>(0, 0), +) / Double(top.count)
        return Pair(bToA: translation(t.x, t.y), inliers: top.count, weak: true)
    }

    /// Largest departure of a 3:2 frame's corners from a pure translation, in width units.
    private static func deformation(_ H: simd_double3x3) -> Double {
        let c = [SIMD2<Double>(0, 0), SIMD2(1, 0), SIMD2(0, 0.67), SIMD2(1, 0.67)]
        let d = c.map { apply(H, $0) - $0 }
        let mean = d.reduce(SIMD2<Double>(0, 0), +) / 4
        return d.map { simd_distance($0, mean) }.max() ?? 0
    }

    /// Least-squares homography b → a (h33 = 1), about the frame centre for good conditioning.
    private static func homography(_ m: [Match]) -> simd_double3x3? {
        let c = SIMD2<Double>(0.5, 0.33)
        var A = [Double](repeating: 0, count: 8 * 9)            // normal equations, augmented
        func add(_ r: [Double], _ y: Double) {
            for i in 0..<8 where r[i] != 0 {
                for j in 0..<8 { A[i * 9 + j] += r[i] * r[j] }
                A[i * 9 + 8] += r[i] * y
            }
        }
        for p in m {
            let b = p.b - c, a = p.a - c
            add([b.x, b.y, 1, 0, 0, 0, -a.x * b.x, -a.x * b.y], a.x)
            add([0, 0, 0, b.x, b.y, 1, -a.y * b.x, -a.y * b.y], a.y)
        }
        for i in 0..<8 {                                        // Gauss–Jordan with pivoting
            guard let p = (i..<8).max(by: { abs(A[$0 * 9 + i]) < abs(A[$1 * 9 + i]) }), abs(A[p * 9 + i]) > 1e-12 else { return nil }
            if p != i { for j in 0..<9 { A.swapAt(i * 9 + j, p * 9 + j) } }
            let d = A[i * 9 + i]
            for j in i..<9 { A[i * 9 + j] /= d }
            for r in 0..<8 where r != i && A[r * 9 + i] != 0 {
                let f = A[r * 9 + i]
                for j in i..<9 { A[r * 9 + j] -= f * A[i * 9 + j] }
            }
        }
        let h = (0..<8).map { A[$0 * 9 + 8] }
        guard h.allSatisfy(\.isFinite) else { return nil }
        let H = simd_double3x3(rows: [SIMD3(h[0], h[1], h[2]), SIMD3(h[3], h[4], h[5]), SIMD3(h[6], h[7], 1)])
        let r = translation(c.x, c.y) * H * translation(-c.x, -c.y)
        return r.columns.2.z != 0 ? r * (1 / r.columns.2.z) : nil
    }

    static func translation(_ x: Double, _ y: Double) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3(1, 0, x), SIMD3(0, 1, y), SIMD3(0, 0, 1)])
    }

    static func apply(_ H: simd_double3x3, _ p: SIMD2<Double>) -> SIMD2<Double> {
        let q = H * SIMD3(p.x, p.y, 1)
        return SIMD2(q.x, q.y) / q.z
    }

    // MARK: Exposure

    /// EV to add to frame b so that it matches a: median over the overlap, ignoring near-black
    /// and near-clipped areas.
    static func exposureOffset(_ a: Frame, _ b: Frame, bToA: simd_double3x3) -> Double {
        let A = a.luminance, B = b.luminance, W = Double(B.w)
        func mean(_ p: Plane, _ x: Int, _ y: Int) -> Float {     // 5 × 5
            var s: Float = 0
            for j in -2...2 { for i in -2...2 { s += p.v[(y + j) * p.w + x + i] } }
            return s / 25
        }
        var d: [Float] = []
        for y in stride(from: 6, to: B.h - 6, by: 4) {
            for x in stride(from: 6, to: B.w - 6, by: 4) {
                let q = apply(bToA, SIMD2((Double(x) + 0.5) / W, (Double(B.h - y) - 0.5) / W))
                let X = Int((q.x * W - 0.5).rounded()), Y = Int((Double(A.h) - q.y * W - 0.5).rounded())
                guard X >= 6, X < A.w - 6, Y >= 6, Y < A.h - 6 else { continue }
                let va = mean(A, X, Y), vb = mean(B, x, y)
                if min(va, vb) > 0.002, max(va, vb) < 0.8 { d.append(log2f(va / vb)) }
            }
        }
        guard d.count > 50 else { return 0 }
        d.sort()
        return Double(d[d.count / 2])
    }
}
