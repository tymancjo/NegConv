import CoreImage
import Foundation
import simd

/// A virtual panorama: a small JSON file (`<name>.negpano`) in the roll folder that says which
/// RAW frames belong together and how they fit. It holds no pixels. Wherever a RAW file would be
/// decoded, the frames are decoded and stitched in linear light, before any edit, so white
/// balance, exposure, highlights and noise reduction work as on a single RAW.
struct Panorama: Codable, Equatable {
    static let fileExtension = "negpano"
    static let maxFrames = 9

    struct Frame: Codable, Equatable {
        /// File name in the same folder.
        var name: String
        /// Frame → reference frame, row by row. Units: frame width, y-up, origin lower left.
        var transform: [Double]
        /// Exposure match to the reference frame, in EV.
        var gainEV: Double

        var matrix: simd_double3x3 {
            let t = transform
            guard t.count == 9 else { return matrix_identity_double3x3 }
            return simd_double3x3(rows: [SIMD3(t[0], t[1], t[2]), SIMD3(t[3], t[4], t[5]), SIMD3(t[6], t[7], t[8])])
        }
    }

    var app = "NegConv"
    var version = 1
    /// Full-resolution size of each frame.
    var frameWidth: Int
    var frameHeight: Int
    var frames: [Frame]
    /// Its white balance (as shot) and exposure are used for all frames.
    var reference: Int
    /// Canvas in full-resolution pixels of the reference frame, y-up; whole numbers, so the
    /// reference frame's pixels are copied, not resampled.
    var originX: Int
    var originY: Int
    var width: Int
    var height: Int
    /// File name of the panorama this one is another version of (see `FrameVersion`).
    var versionOf: String?

    var size: CGSize { CGSize(width: width, height: height) }

    // MARK: Files

    static func isPanorama(_ url: URL) -> Bool { url.pathExtension.lowercased() == fileExtension }

    static func load(_ url: URL) throws -> Panorama {
        guard let data = try? Data(contentsOf: url), let p = try? JSONDecoder().decode(Panorama.self, from: data),
              !p.frames.isEmpty, p.frames.indices.contains(p.reference), p.width > 0, p.height > 0, p.frameWidth > 0
        else { throw PanoramaError.damaged(url.lastPathComponent) }
        return p
    }

    func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    func urls(besides url: URL) -> [URL] {
        frames.map { url.deletingLastPathComponent().appendingPathComponent($0.name) }
    }

    /// The RAW file that stands for `url` where camera, date or EXIF are read: the reference
    /// frame of a panorama, the RAW file of a version, else the file itself.
    static func metadataSource(_ url: URL) -> URL {
        guard isPanorama(url), let p = try? load(url) else { return (try? FrameVersion.raw(url)) ?? url }
        return p.urls(besides: url)[p.reference]
    }

    // MARK: Building

    struct Built {
        var panorama: Panorama
        /// Largest rectangle without empty corners, normalised y-up.
        var crop: CGRect
        /// Frames placed by a translation only (few reliable matches).
        var weak: [String]
    }

    /// Align `urls` (2…9 frames of one camera, same size). `progress` runs 0…1.
    static func build(_ urls: [URL], progress: @Sendable (Double) -> Void) throws -> Built {
        guard urls.count >= 2 else { throw PanoramaError.tooFew }
        let settings = try asShotSettings(of: urls[0])
        var native: CGSize?
        var prepared: [PanoramaAligner.Frame] = []
        let pairs = urls.count * (urls.count - 1) / 2
        let steps = Double(urls.count * 2 + pairs)
        for u in urls {
            try Task.checkCancellation()
            let (image, size) = try autoreleasepool {
                try RawDecoder.frozenImage(url: u, settings: settings, scale: nil, maxLongEdge: PanoramaAligner.workingWidth)
            }
            if let native, native != size { throw PanoramaError.differentSizes }
            native = size
            prepared.append(autoreleasepool { PanoramaAligner.prepare(image) })
            progress(Double(prepared.count * 2) / steps)
        }
        let n = urls.count
        var links: [(a: Int, b: Int, pair: PanoramaAligner.Pair)] = []
        var done = 0
        for a in 0..<n { for b in (a + 1)..<n {
            try Task.checkCancellation()
            if let p = PanoramaAligner.match(prepared[a], prepared[b]) { links.append((a, b, p)) }
            done += 1
            progress(Double(n * 2 + done) / steps)
        } }

        // Strongest links first until every frame hangs on (maximum spanning tree); full
        // homographies always before translation-only ones.
        links.sort { ($0.pair.weak ? 0 : 1, $0.pair.inliers) > ($1.pair.weak ? 0 : 1, $1.pair.inliers) }
        var group = Array(0..<n)
        var tree: [(a: Int, b: Int, pair: PanoramaAligner.Pair)] = []
        for l in links where group[l.a] != group[l.b] {
            let from = group[l.b], to = group[l.a]
            group = group.map { $0 == from ? to : $0 }
            tree.append(l)
        }
        if tree.count < n - 1 {
            let main = Dictionary(grouping: group, by: { $0 }).max { $0.value.count < $1.value.count }!.key
            throw PanoramaError.noMatch((0..<n).filter { group[$0] != main || tree.isEmpty }.map { urls[$0].lastPathComponent })
        }

        // Reference: the frame with the fewest links to the farthest one (the middle).
        func reach(from r: Int) -> [(frame: Int, H: simd_double3x3, ev: Double, depth: Int, weak: Bool)] {
            var out = [(frame: r, H: matrix_identity_double3x3, ev: 0.0, depth: 0, weak: false)]
            var i = 0
            while i < out.count {
                let p = out[i]; i += 1
                for l in tree {
                    let next: Int, H: simd_double3x3
                    if l.a == p.frame { next = l.b; H = l.pair.bToA } else if l.b == p.frame { next = l.a; H = l.pair.bToA.inverse } else { continue }
                    guard !out.contains(where: { $0.frame == next }) else { continue }
                    let ev = PanoramaAligner.exposureOffset(prepared[p.frame], prepared[next], bToA: H)
                    out.append((next, p.H * H, p.ev + ev, p.depth + 1, p.weak || l.pair.weak))
                }
            }
            return out
        }
        func depth(_ r: Int) -> Int {
            var d = [r: 0], queue = [r]
            while let f = queue.first {
                queue.removeFirst()
                for l in tree where l.a == f || l.b == f {
                    let o = l.a == f ? l.b : l.a
                    if d[o] == nil { d[o] = d[f]! + 1; queue.append(o) }
                }
            }
            return d.values.max() ?? 0
        }
        let ref = (0..<n).min { (depth($0), abs(2 * $0 - n + 1)) < (depth($1), abs(2 * $1 - n + 1)) }!
        let placed = reach(from: ref).sorted { $0.frame < $1.frame }

        let W = Double(native!.width), H = Double(native!.height)
        let corners = placed.flatMap { p in
            [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, H / W), SIMD2(1, H / W)].map { PanoramaAligner.apply(p.H, $0) * W }
        }
        let x0 = corners.map(\.x).min()!.rounded(.down), x1 = corners.map(\.x).max()!.rounded(.up)
        let y0 = corners.map(\.y).min()!.rounded(.down), y1 = corners.map(\.y).max()!.rounded(.up)
        guard x1 - x0 < W * 10, y1 - y0 < W * 10 else { throw PanoramaError.noMatch(urls.map(\.lastPathComponent)) }

        let pano = Panorama(frameWidth: Int(W), frameHeight: Int(H), frames: placed.map { p in
            let m = p.H * (1 / p.H.columns.2.z), t = m.transpose
            return Frame(name: urls[p.frame].lastPathComponent,
                         transform: [t.columns.0, t.columns.1, t.columns.2].flatMap { [$0.x, $0.y, $0.z] },
                         gainEV: p.ev)
        }, reference: ref, originX: Int(x0), originY: Int(y0), width: Int(x1 - x0), height: Int(y1 - y0))
        return Built(panorama: pano, crop: pano.fullCrop(), weak: placed.filter(\.weak).map { urls[$0.frame].lastPathComponent })
    }

    /// The decode settings with the reference frame's white balance written out: "as shot" would
    /// give every frame its own.
    private static func asShotSettings(of reference: URL) throws -> DecodeSettings {
        let wb = try RawDecoder.openFilter(reference).asShot
        return DecodeSettings(temperature: wb.temperature, tint: wb.tint)
    }

    /// The seam map only depends on the panorama, not on the edit: keep the last one.
    private static let mapLock = NSLock()
    nonisolated(unsafe) private static var lastMap: (panorama: Panorama, map: SeamMap)?

    private func cachedSeamMap() -> SeamMap {
        Self.mapLock.lock(); defer { Self.mapLock.unlock() }
        if let l = Self.lastMap, l.panorama == self { return l.map }
        let m = seamMap()
        Self.lastMap = (self, m)
        return m
    }

    // MARK: Seams

    /// Blend weights on a coarse grid over the canvas, top row first.
    /// Each point belongs to the frame whose centre is nearest: the seams run through the middle
    /// of the overlaps, away from the soft, darker edges of the image circle. `sharp` switches
    /// there within a few pixels and carries the detail, so nothing is seen double; `wide` fades
    /// over a tenth of the frame and carries the smooth tones, so skies don't show a step.
    struct SeamMap {
        var w: Int, h: Int
        var sharp: [[Float]]
        var wide: [[Float]]
        var covered: [Bool]
    }

    func seamMap(longEdge: Int = 1200) -> SeamMap {
        let k = Double(longEdge) / Double(max(width, height))
        let w = max(2, Int((Double(width) * k).rounded())), h = max(2, Int((Double(height) * k).rounded()))
        let W = Double(frameWidth), aspect = Double(frameHeight) / W
        let n = frames.count
        let inv = frames.map { $0.matrix.inverse }
        let centres = frames.map { PanoramaAligner.apply($0.matrix, SIMD2(0.5, aspect / 2)) }
        var gaps: [Double] = []
        for i in 0..<n { if let g = (0..<n).filter({ $0 != i }).map({ simd_distance(centres[i], centres[$0]) }).min() { gaps.append(g) } }
        let gap = max(gaps.isEmpty ? 1 : gaps.reduce(0, +) / Double(gaps.count), 0.05)
        // Weights ∝ exp(−distance² / T): across a seam that is a logistic step of length T / (2 · gap).
        let tWide = 2 * gap * 0.02, tSharp = 2 * gap * 0.0004
        func step(_ a: Double, _ b: Double, _ x: Double) -> Double {
            let t = min(max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t)
        }
        var map = SeamMap(w: w, h: h, sharp: Array(repeating: [Float](repeating: 0, count: w * h), count: n),
                          wide: Array(repeating: [Float](repeating: 0, count: w * h), count: n),
                          covered: [Bool](repeating: false, count: w * h))
        var dist = [Double](repeating: 0, count: n), edge = dist
        for r in 0..<h {
            let y = ((Double(h - r) - 0.5) / Double(h) * Double(height) + Double(originY)) / W
            for c in 0..<w {
                let q = SIMD2(((Double(c) + 0.5) / Double(w) * Double(width) + Double(originX)) / W, y)
                var nearest = Double.infinity
                for i in 0..<n {
                    let p = PanoramaAligner.apply(inv[i], q)
                    edge[i] = min(p.x, 1 - p.x, p.y, aspect - p.y)
                    dist[i] = simd_distance_squared(q, centres[i])
                    if edge[i] > 0.006 { nearest = min(nearest, dist[i]) }
                }
                let at = r * w + c
                for i in 0..<n where edge[i] > -0.004 {
                    if edge[i] > 0.0005 { map.covered[at] = true }
                    // Tiny floor: the only frame at the canvas border still gets all the weight.
                    var s = 0.001, l = 0.001
                    if edge[i] > 0.004, nearest.isFinite {
                        let d = max(dist[i] - nearest, 0)
                        s += step(0.004, 0.008, edge[i]) * exp(-d / tSharp)
                        l += step(0.004, 0.04, edge[i]) * exp(-d / tWide)
                    }
                    map.sharp[i][at] = Float(s)
                    map.wide[i][at] = Float(l)
                }
            }
        }
        return map
    }

    /// Largest rectangle covered by frames everywhere, normalised y-up, one grid cell inside.
    func fullCrop() -> CGRect {
        let m = seamMap(longEdge: 800)
        var heights = [Int](repeating: 0, count: m.w + 1)
        var best = (area: 0, x: 0, y: 0, w: m.w, h: m.h)
        for y in 0..<m.h {
            for x in 0..<m.w { heights[x] = m.covered[y * m.w + x] ? heights[x] + 1 : 0 }
            var stack: [Int] = []
            for x in 0...m.w {
                while let top = stack.last, heights[top] >= heights[x] {
                    stack.removeLast()
                    let h = heights[top], left = (stack.last ?? -1) + 1, w = x - left
                    if w * h > best.area { best = (w * h, left, y - h + 1, w, h) }
                }
                stack.append(x)
            }
        }
        let W = CGFloat(m.w), H = CGFloat(m.h)
        return CGRect(x: CGFloat(best.x + 1) / W, y: 1 - CGFloat(best.y + best.h - 1) / H,
                      width: CGFloat(max(best.w - 2, 1)) / W, height: CGFloat(max(best.h - 2, 1)) / H)
    }

    // MARK: Rendering

    /// Stitched linear image, origin (0, 0). `images`: the frames, decoded with the same settings
    /// at the same scale. `scale` = canvas pixels per full-resolution pixel.
    func stitched(_ images: [CIImage], scale: Double) -> CIImage? {
        let map = cachedSeamMap()
        let W = Double(frameWidth)
        let canvas = CGRect(x: 0, y: 0, width: (Double(width) * scale).rounded(.down),
                            height: (Double(height) * scale).rounded(.down))
        // Canvas pixel → reference frame, in width units.
        let toRef = simd_double3x3(rows: [SIMD3(1 / (W * scale), 0, Double(originX) / W),
                                          SIMD3(0, 1 / (W * scale), Double(originY) / W), SIMD3(0, 0, 1)])
        let zero = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: canvas)
        var detail = zero, tones = zero
        for (i, f) in frames.enumerated() {
            let img = images[i], e = img.extent
            let k = Double(e.width)
            let M = simd_double3x3(diagonal: SIMD3(k, k, 1)) * f.matrix.inverse * toRef      // canvas px → frame px
            // Smooth tones: blurred inside the frame (edges repeated), then placed.
            let soft = img.clampedToExtent().applyingGaussianBlur(sigma: k * 0.01).cropped(to: e)
            var bytes = [Float](repeating: 1, count: map.w * map.h * 4)
            for j in 0..<(map.w * map.h) { bytes[j * 4] = map.sharp[i][j]; bytes[j * 4 + 1] = map.wide[i][j] }
            // Plain numbers, not colours: no colour space.
            let weights = CIImage(bitmapData: bytes.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: map.w * 16,
                                  size: CGSize(width: map.w, height: map.h), format: .RGBAf, colorSpace: nil)
                .clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: canvas.width / CGFloat(map.w), y: canvas.height / CGFloat(map.h)))
                .cropped(to: canvas)
            guard let full = Self.warped(img, M, canvas, cubic: true),
                  let low = Self.warped(soft, M, canvas, cubic: false) else { return nil }
            let gain = NSNumber(value: exp2(f.gainEV))
            guard let d = Kernels.panoDetail.apply(extent: canvas, arguments: [detail, full, low, weights, gain]),
                  let t = Kernels.panoTones.apply(extent: canvas, arguments: [tones, low, weights, gain]) else { return nil }
            detail = d
            tones = t
        }
        return Kernels.panoMerge.apply(extent: canvas, arguments: [detail, tones])
    }

    /// `M`: canvas pixel → image pixel.
    private static func warped(_ image: CIImage, _ M: simd_double3x3, _ canvas: CGRect, cubic: Bool) -> CIImage? {
        let e = image.extent
        let t = M.transpose
        func v(_ c: SIMD3<Double>) -> CIVector { CIVector(x: c.x, y: c.y, z: c.z) }
        return Kernels.panoWarp.apply(extent: canvas, roiCallback: { _, r in
            let p = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                     CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)].map {
                PanoramaAligner.apply(M, SIMD2($0.x, $0.y))
            }
            let x0 = p.map(\.x).min()!, x1 = p.map(\.x).max()!, y0 = p.map(\.y).min()!, y1 = p.map(\.y).max()!
            guard [x0, x1, y0, y1].allSatisfy(\.isFinite) else { return e }
            let need = CGRect(x: x0 - 3, y: y0 - 3, width: x1 - x0 + 6, height: y1 - y0 + 6).integral.intersection(e)
            return need.isNull ? CGRect(x: e.minX, y: e.minY, width: 1, height: 1) : need
        }, arguments: [image, v(t.columns.0), v(t.columns.1), v(t.columns.2),
                       CIVector(x: e.width, y: e.height), NSNumber(value: cubic ? 1 : 0)])
    }
}

enum PanoramaError: LocalizedError {
    case damaged(String), missing(String), tooFew, differentSizes, noMatch([String])

    var errorDescription: String? {
        switch self {
        case .damaged(let n): "\(n) can't be read as a panorama."
        case .missing(let n): "The panorama needs \(n), which isn't in the folder any more."
        case .tooFew: "Choose at least two frames."
        case .differentSizes: "The frames have different sizes. Use frames from one camera, all landscape or all portrait."
        case .noMatch(let n): "Couldn't find where these frames overlap: \(n.joined(separator: ", ")). They need roughly a fifth of the picture in common, with some detail in it."
        }
    }
}
