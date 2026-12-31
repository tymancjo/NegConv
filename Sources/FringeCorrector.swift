import CoreImage
import Foundation
import ImageIO
import simd

/// Removes colour fringes (lateral chromatic aberration): a lens draws red and blue slightly larger
/// or smaller than green. The shift of each colour grows with the distance from the lens axis:
///
///     d(p) = (k₀ + k₁ r² + k₂ r⁴) · (p − centre),   r = |p − centre|
///
/// The centre is free, because a shift lens moves its axis far away from the middle of the frame
/// (2200 px of a D810 frame on a 35 mm PC Nikkor). The frames of a panorama share one lens, so they
/// share the k and differ only in the centre.
///
/// Units: half the frame's long edge, origin in the middle of the frame, y-up. So a profile measured
/// at full resolution fits every decode scale.
///
/// Red, green and blue mean the sensor's own colours. After the camera's colour matrix every channel
/// is a mix of all three, and moving a mix leaves a thin line. So measuring and moving happen in
/// approximate camera RGB, before the frame is stitched or edited.
struct FringeProfile: Codable, Equatable {
    var red: SIMD3<Double>
    var blue: SIMD3<Double>
    var centre: SIMD2<Double>

    static func shift(_ k: SIMD3<Double>, _ p: SIMD2<Double>, _ centre: SIMD2<Double>) -> SIMD2<Double> {
        let u = p - centre, r2 = simd_length_squared(u)
        return (k.x + r2 * (k.y + r2 * k.z)) * u
    }
}

enum FringeCorrector {

    // MARK: - Camera colours

    /// Linear sRGB → white-balanced camera RGB, rows adding up to 1 (greys stay grey).
    struct CameraColour {
        var toCamera: simd_double3x3
        var fromCamera: simd_double3x3

        /// XYZ → camera matrices as published by Adobe (DNG). Sensors are alike enough that the
        /// D810's serves for cameras not listed.
        init(model: String) {
            let m: [Double] = model.contains("D750")
                ? [9020, -2890, -715, -4535, 12436, 2348, -934, 1919, 7086]
                : [9369, -3195, -791, -4488, 12430, 2301, -893, 1796, 6872]
            let camera = simd_double3x3(rows: [SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8])])
            let xyz = simd_double3x3(rows: [SIMD3(0.4124564, 0.3575761, 0.1804375), SIMD3(0.2126729, 0.7151522, 0.0721750),
                                            SIMD3(0.0193339, 0.1191920, 0.9503041)])
            let r = (camera * xyz).transpose
            toCamera = simd_double3x3(rows: [r.columns.0 / r.columns.0.sum(), r.columns.1 / r.columns.1.sum(),
                                             r.columns.2 / r.columns.2.sum()])
            fromCamera = toCamera.inverse
        }

        var rowsToCamera: [CIVector] { Self.rows(toCamera) }
        var rowsFromCamera: [CIVector] { Self.rows(fromCamera) }

        private static func rows(_ m: simd_double3x3) -> [CIVector] {
            let t = m.transpose
            return [t.columns.0, t.columns.1, t.columns.2].map { CIVector(x: $0.x, y: $0.y, z: $0.z) }
        }
    }

    // MARK: - Correcting

    /// `image`: linear decode of the whole frame at any scale, origin at (0, 0).
    static func corrected(_ image: CIImage, _ p: FringeProfile, camera: String) -> CIImage {
        let e = image.extent, half = max(e.width, e.height) / 2
        let c = CameraColour(model: camera)
        func v3(_ v: SIMD3<Double>) -> CIVector { CIVector(x: v.x, y: v.y, z: v.z) }
        let place = CIVector(x: e.width / 2 + p.centre.x * half, y: e.height / 2 + p.centre.y * half, z: half)
        let reach = (maxShift(p, aspect: min(e.width, e.height) / max(e.width, e.height), portrait: e.height > e.width) * half)
            .rounded(.up) + 3
        return Kernels.fringeFix.apply(extent: e, roiCallback: { _, r in
            let need = r.insetBy(dx: -reach, dy: -reach).integral.intersection(e)
            return need.isNull ? CGRect(x: e.minX, y: e.minY, width: 1, height: 1) : need
        }, arguments: [image, v3(p.red), v3(p.blue), place, CIVector(x: e.width, y: e.height)]
            + c.rowsToCamera + c.rowsFromCamera) ?? image
    }

    /// Largest shift anywhere in the frame, in half long edges.
    static func maxShift(_ p: FringeProfile, aspect: Double, portrait: Bool) -> Double {
        let x = portrait ? aspect : 1, y = portrait ? 1 : aspect
        var top = 0.0
        for i in -4...4 { for j in -4...4 {
            let q = SIMD2(x * Double(i) / 4, y * Double(j) / 4)
            top = max(top, simd_length(FringeProfile.shift(p.red, q, p.centre)),
                      simd_length(FringeProfile.shift(p.blue, q, p.centre)))
        } }
        return top
    }

    // MARK: - Profiles (measured once per set of files)

    private struct Stored: Codable { var profiles: [FringeProfile] }

    private static let lock = NSLock()
    /// Empty = measured, nothing worth correcting.
    nonisolated(unsafe) private static var known: [String: [FringeProfile]] = [:]

    /// Lens profiles of `urls`, which were taken with the same lens: one photo or the frames of a
    /// panorama. nil if there are no measurable fringes. The first call decodes every file once at
    /// full resolution; later calls, also after a restart, read the stored result.
    static func profiles(for urls: [URL]) throws -> [FringeProfile]? {
        lock.lock(); defer { lock.unlock() }          // one measurement at a time; decodes need memory
        let key = Self.key(urls)
        if let p = known[key] { return p.isEmpty ? nil : p }
        let file = folder.appendingPathComponent(key + ".json")
        if let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Stored.self, from: d),
           s.profiles.isEmpty || s.profiles.count == urls.count {
            known[key] = s.profiles
            return s.profiles.isEmpty ? nil : s.profiles
        }
        let frames = try urls.map { u in
            try Task.checkCancellation()
            return try autoreleasepool { try measure(u) }
        }
        let p = fit(frames) ?? []
        known[key] = p
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Stored(profiles: p)).write(to: file, options: .atomic)
        return p.isEmpty ? nil : p
    }

    private static let folder = ThumbnailCache.folder.deletingLastPathComponent()
        .appendingPathComponent("Fringes", isDirectory: true)

    /// Changes with the method and with the files (name, size, date), not with where they are.
    private static func key(_ urls: [URL]) -> String {
        "v1-" + Fingerprint.of(urls.map { u -> String in
            let a = try? FileManager.default.attributesOfItem(atPath: u.path)
            let date = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(u.lastPathComponent)|\((a?[.size] as? NSNumber)?.int64Value ?? 0)|\(Int(date))"
        })
    }

    // MARK: - Measuring

    /// Shift of one colour against green in one small patch, with its uncertainty.
    struct Sample {
        var p: SIMD2<Double>
        var d: SIMD2<Double>
        var sigma: SIMD2<Double>
    }
    struct Frame {
        var red: [Sample]
        var blue: [Sample]
        /// Full-resolution pixels per unit.
        var half: Double
    }

    static func measure(_ url: URL) throws -> Frame {
        // Always the same decode, so the result doesn't depend on the edit.
        let image = try RawDecoder.frozenImage(url: url, settings: DecodeSettings(asShot: true), scale: 1).image
        return samples(image, camera: RawDecoder.cameraModel(url))
    }

    /// Fine detail of the camera's red, green and blue (log₂, lightly smoothed, large structures
    /// removed) is compared in patches of 96 full-resolution pixels. Where a colour is shifted by d,
    /// c(p) = g(p + d) ≈ g + ∇g · d, which is a small linear fit per patch.
    static func samples(_ image: CIImage, camera: String) -> Frame {
        let e = image.extent
        let W = Int(e.width) / 2, H = Int(e.height) / 2
        let half = Double(max(e.width, e.height)) / 2
        let empty = Frame(red: [], blue: [], half: half)
        let rows = CameraColour(model: camera).rowsToCamera
        func blurred(_ i: CIImage, _ s: Double) -> CIImage { i.clampedToExtent().applyingGaussianBlur(sigma: s).cropped(to: e) }
        let small = CGAffineTransform(scaleX: 0.5, y: 0.5)
        let bounds = CGRect(x: 0, y: 0, width: W, height: H)
        guard W > 200, H > 200,
              let log = Kernels.fringeLog.apply(extent: e, arguments: [blurred(image, 2)] + rows),
              let band = Kernels.fringeBand.apply(extent: e, arguments: [log, blurred(log, 12)]),
              let mask = Kernels.fringeMask.apply(extent: e, arguments: [image] + rows)
        else { return empty }
        var px = [Float](repeating: 0, count: W * H * 4)
        var ok = [Float](repeating: 0, count: W * H)
        px.withUnsafeMutableBytes {
            RenderEngine.previewContext.render(band.clampedToExtent().transformed(by: small), toBitmap: $0.baseAddress!, rowBytes: W * 16, bounds: bounds,
                                               format: .RGBAf, colorSpace: RenderEngine.workingSpace)
        }
        ok.withUnsafeMutableBytes {
            RenderEngine.previewContext.render(mask.clampedToExtent().transformed(by: small), toBitmap: $0.baseAddress!, rowBytes: W * 4, bounds: bounds,
                                               format: .Rf, colorSpace: nil)
        }

        let n = 48, columns = (W - 24) / n, lines = (H - 24) / n
        var out = [(Sample?, Sample?)](repeating: (nil, nil), count: columns * lines)
        px.withUnsafeBufferPointer { px in ok.withUnsafeBufferPointer { ok in out.withUnsafeMutableBufferPointer { out in
            nonisolated(unsafe) let px = px, ok = ok, out = out
            DispatchQueue.concurrentPerform(iterations: lines) { l in
                for c in 0..<columns {
                    let x0 = 12 + c * n, y0 = 12 + l * n
                    var good: Float = 0
                    for y in y0..<(y0 + n) { for x in x0..<(x0 + n) { good += ok[y * W + x] } }
                    guard good >= 0.98 * Float(n * n) else { continue }
                    let p = SIMD2((Double(x0 + n / 2) * 2 - Double(e.width) / 2) / half,
                                  (Double(e.height) / 2 - Double(y0 + n / 2) * 2) / half)
                    func shift(_ channel: Int) -> Sample? { patch(px, W, x0, y0, n, channel, p, half) }
                    out[l * columns + c] = (shift(0), shift(2))
                }
            }
        } } }
        return Frame(red: out.compactMap(\.0), blue: out.compactMap(\.1), half: half)
    }

    private static func patch(_ px: UnsafeBufferPointer<Float>, _ W: Int, _ x0: Int, _ y0: Int, _ n: Int,
                              _ channel: Int, _ p: SIMD2<Double>, _ half: Double) -> Sample? {
        // Normal equations of c = k·g + a·∂g/∂x + b·∂g/∂y + const. Bitmap rows run downwards.
        var A = simd_double4x4(0), v = SIMD4<Double>(), cc = 0.0
        for y in y0..<(y0 + n) { for x in x0..<(x0 + n) {
            let i = (y * W + x) * 4
            let row = SIMD4(Double(px[i + 1]), Double(px[i + 5] - px[i - 3]) / 2,
                            Double(px[i + 1 - W * 4] - px[i + 1 + W * 4]) / 2, 1)
            let c = Double(px[i + channel])
            A.columns.0 += row * row.x; A.columns.1 += row * row.y; A.columns.2 += row * row.z; A.columns.3 += row
            v += row * c; cc += c * c
        } }
        let N = Double(n * n)
        let gg = A.columns.0.x / N - pow(A.columns.0.w / N, 2), vc = cc / N - pow(v.w / N, 2)
        let gc = v.x / N - A.columns.0.w * v.w / N / N
        guard gg > 0.0036, vc > 0, gc > 0.9 * (gg * vc).squareRoot() else { return nil }     // flat or not alike
        for i in 0..<4 { A[i][i] += 1e-6 }
        let inv = A.inverse, q = inv * v
        guard q.x > 0.3 else { return nil }
        let noise = max(cc - simd_dot(q, v), 0) / N / (q.x * q.x)
        // Half-size pixels → full-resolution pixels.
        let d = SIMD2(q.y, q.z) / q.x * 2
        let s = SIMD2(max(inv[1][1], 0) * noise, max(inv[2][2], 0) * noise).squareRoot() * 2
        guard simd_length(d) < 8, d.x.isFinite, d.y.isFinite else { return nil }
        return Sample(p: p, d: d / half, sigma: s / half)
    }

    // MARK: - Fitting

    /// Levenberg–Marquardt with a robust loss over all frames: six k shared, one centre per frame.
    static func fit(_ frames: [Frame]) -> [FringeProfile]? {
        guard let half = frames.first?.half else { return nil }
        let count = frames.map { $0.red.count + $0.blue.count }.reduce(0, +)
        guard count >= 80 else { return nil }
        let n = 6 + 2 * frames.count
        // Work in full-resolution pixels. Weak priors keep what the picture doesn't determine tame:
        // a frame without fringes has no centre.
        let prior: [Double] = [6, 2, 0.7, 6, 2, 0.7] + [Double](repeating: 0.6, count: 2 * frames.count)
        struct Item { var p: SIMD2<Double>, d: SIMD2<Double>, w: SIMD2<Double>, frame: Int, k: Int }
        let items = frames.enumerated().flatMap { i, f in
            [(f.red, 0), (f.blue, 3)].flatMap { list, k in list.map { s -> Item in
                let e = s.sigma * half
                return Item(p: s.p, d: s.d * half, w: 1 / (e * e + 0.0025).squareRoot(), frame: i, k: k)
            } }
        }
        func cost(_ q: [Double], _ items: [Item]) -> Double {
            var c = 0.0
            for i in items {
                let m = FringeProfile.shift(SIMD3(q[i.k], q[i.k + 1], q[i.k + 2]), i.p, SIMD2(q[6 + 2 * i.frame], q[7 + 2 * i.frame]))
                let r = (m - i.d) * i.w
                c += 2 * ((1 + r.x * r.x).squareRoot() + (1 + r.y * r.y).squareRoot() - 2)
            }
            for j in 0..<n { c += pow(q[j] / prior[j], 2) }
            return c
        }
        func solve(from start: [Double], _ items: [Item], steps: Int) -> ([Double], Double) {
            var q = start, best = cost(q, items), damping = 1e-2
            for _ in 0..<steps {
                var A = [Double](repeating: 0, count: n * n), b = [Double](repeating: 0, count: n)
                for i in items {
                    let cx = 6 + 2 * i.frame, k = SIMD3(q[i.k], q[i.k + 1], q[i.k + 2])
                    let u = i.p - SIMD2(q[cx], q[cx + 1]), r2 = simd_length_squared(u)
                    let s = k.x + r2 * (k.y + r2 * k.z), ds = 2 * (k.y + 2 * r2 * k.z)       // ds = (∂s/∂r)/r
                    let index = [i.k, i.k + 1, i.k + 2, cx, cx + 1]
                    for axis in 0..<2 {
                        let r = (s * u[axis] - i.d[axis]) * i.w[axis]
                        let w = 1 / (1 + r * r).squareRoot()
                        let g = [u[axis], u[axis] * r2, u[axis] * r2 * r2,
                                 -(ds * u.x * u[axis] + (axis == 0 ? s : 0)),
                                 -(ds * u.y * u[axis] + (axis == 1 ? s : 0))]
                        for a in 0..<5 {
                            let ga = g[a] * i.w[axis]
                            b[index[a]] -= w * ga * r
                            for c in 0..<5 { A[index[a] * n + index[c]] += w * ga * g[c] * i.w[axis] }
                        }
                    }
                }
                for j in 0..<n { A[j * n + j] += 1 / (prior[j] * prior[j]); b[j] -= q[j] / (prior[j] * prior[j]) }
                var improved = false
                while damping < 1e8 {
                    var M = A
                    for j in 0..<n { M[j * n + j] *= 1 + damping }
                    guard let step = linearSolve(M, b, n) else { damping *= 10; continue }
                    let next = zip(q, step).map { $0 + $1 }
                    let c = cost(next, items)
                    if c < best {
                        improved = best - c > 1e-6 * best
                        q = next; best = c; damping = max(damping / 10, 1e-9)
                        break
                    }
                    damping *= 10
                }
                if !improved { break }
            }
            return (q, best)
        }
        // The centre can be anywhere, so start from several places, on a part of the samples.
        let stride = max(1, items.count / (400 * frames.count))
        let some = items.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        var top: ([Double], Double)?
        for c in [SIMD2(0.0, 0.0), SIMD2(0.6, 0), SIMD2(-0.6, 0), SIMD2(0, 0.6), SIMD2(0, -0.6)] {
            for sign in [1.0, -1.0] {
                let k = [sign, 0, 0, -sign, 0, 0]
                let r = solve(from: k + frames.flatMap { _ in [c.x, c.y] }, some, steps: 15)
                if r.1 < top?.1 ?? .infinity { top = r }
            }
        }
        guard let start = top?.0 else { return nil }
        let (q, best) = solve(from: start, items, steps: 40)
        let nothing = cost([Double](repeating: 0, count: n), items)
        let red = SIMD3(q[0], q[1], q[2]) / half, blue = SIMD3(q[3], q[4], q[5]) / half
        let out = frames.indices.map { FringeProfile(red: red, blue: blue, centre: SIMD2(q[6 + 2 * $0], q[7 + 2 * $0])) }
        // Believe it only if it explains a good part of what was measured, stays within what a lens
        // does, and is large enough to see.
        let reach = out.map { max(maxShift($0, aspect: 0.67, portrait: false), maxShift($0, aspect: 0.67, portrait: true)) * half }
        guard best < 0.8 * nothing, reach.max()! < 10, reach.max()! > 0.3 else { return nil }
        return out
    }

    private static func linearSolve(_ m: [Double], _ v: [Double], _ n: Int) -> [Double]? {
        var A = m, b = v
        for i in 0..<n {
            guard let p = (i..<n).max(by: { abs(A[$0 * n + i]) < abs(A[$1 * n + i]) }), abs(A[p * n + i]) > 1e-14 else { return nil }
            if p != i { for j in 0..<n { A.swapAt(i * n + j, p * n + j) }; b.swapAt(i, p) }
            for r in (i + 1)..<n where A[r * n + i] != 0 {
                let f = A[r * n + i] / A[i * n + i]
                for j in i..<n { A[r * n + j] -= f * A[i * n + j] }
                b[r] -= f * b[i]
            }
        }
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in (i + 1)..<n { b[i] -= A[i * n + j] * b[j] }
            b[i] /= A[i * n + i]
        }
        return b.allSatisfy(\.isFinite) ? b : nil
    }
}
