import Accelerate
import CoreImage

/// One-press starting point for a digital photo: finds Exposure, Highlights, Shadows and the
/// master black and white levels. All are ordinary sliders, so everything stays adjustable.
///
/// It renders a small copy of the photo through the real tone stage and looks at the finished
/// picture, so the photo's own white balance, contrast, base curve, levels and curves count.
/// Brightness is judged on γ 2.2 values, close to how the eye sees it. The targets were tuned on
/// D810 landscapes and compared with hand-made edits of the same photos.
enum SmartAuto {
    /// Mean brightness of an average picture …
    private static let key: Float = 0.54
    /// … and how far a photo is moved towards it. Not all the way: dusk should stay dusk.
    private static let pull: Float = 0.45
    private static let maxExposure: Float = 1.25
    /// Highlights come down only until the brightest 1 % (small glints ignored) is no brighter than this.
    private static let brightest: Float = 0.82
    /// Shadows are raised only until the darkest 10 % reaches this, and never beyond `maxShadows`.
    private static let darkest: Float = 0.21
    private static let maxShadows: Float = 0.5
    /// The base curve's black is a dark grey (≈ 0.1). The black level brings the deepest tones
    /// down to about this, but moves by at most `maxBlack`, so shadows aren't crushed.
    private static let black: Float = 0.07
    private static let maxBlack: Float = 0.05

    /// Then the white level comes down until the brightest tones reach this, so soft scenes don't
    /// stay greyish. Not below `minWhite`: fog and dusk shouldn't turn glaring.
    private static let white: Float = 0.96
    private static let minWhite: Float = 0.86

    private static let edge: CGFloat = 300

    /// `linear`: the framed (cropped) linear decode of a positive. Returns `recipe` with the 
    /// sliders set; nil if the picture can't be measured. The result doesn't depend on where those
    /// sliders stood before. Layers and spots are not looked at.
    static func adjusted(_ recipe: EditRecipe, linear: CIImage) -> EditRecipe? {
        guard recipe.isPositive, let probe = Probe(Pipeline.blackWhite(linear, recipe, colours: Pipeline.blackWhiteColours(linear, recipe, sourceSize: nil))) else { return nil }
        var r = recipe
        r.tone.exposureEV = 0
        r.tone.highlights = 0
        r.tone.shadows = 0
        r.tone.levels.master.black = 0
        r.tone.levels.master.white = 1
        r.shadowStyle = .smart

        guard let start = probe.measure(r)?.mean else { return nil }
        let target = start + pull * (key - start)
        // A bright photo is never exposed up to make room for more Highlights.
        let upTo: Float = start < key ? maxExposure : 0

        // The three sliders affect each other, so they are solved in turn until they settle.
        // Exposure goes half-way after the first round; otherwise it and Shadows can swing.
        for round in 0..<6 {
            let before = r.tone
            let ev = smallest(-maxExposure, upTo) { v in
                probe.measure(r) { $0.exposureEV = v }.map { $0.mean - target }
            }
            r.tone.exposureEV = round == 0 ? ev : (r.tone.exposureEV + ev) / 2
            r.tone.highlights = -smallest(0, 1) { v in
                probe.measure(r) { $0.highlights = -v }.map { brightest - $0.percentile(0.99) }
            }
            r.tone.shadows = smallest(0, maxShadows) { v in
                probe.measure(r) { $0.shadows = v }.map { $0.percentile(0.1) - darkest }
            }
            if abs(before.exposureEV - r.tone.exposureEV) < 0.02,
               abs(before.highlights - r.tone.highlights) < 0.02,
               abs(before.shadows - r.tone.shadows) < 0.02 { break }
        }
        if let deepest = probe.measure(r)?.percentile(0.005) {
            r.tone.levels.master.black = min(max((deepest - black) / (1 - black), 0), maxBlack)
        }
        if let before = probe.measure(r, peak: true) {
            let b = r.tone.levels.master.black
            // Judged on the strongest channel too: an orange sky is far from white, but its red is
            // almost full, and stretching it much further would only bleach the colour.
            let top = max(before.percentile(0.999) / white, before.peak / 1.04)
            let w = min(max(b + top * (1 - b), minWhite), 1)
            if w < 0.995 {
                r.tone.levels.master.white = w
                // That alone would brighten everything: Exposure takes back half of it, so most of
                // what remains is more range. Shadows make up for what the dark parts lost.
                let goal = ((probe.measure(r)?.mean ?? before.mean) + before.mean) / 2
                let highest = r.tone.exposureEV, lift = r.tone.shadows
                for _ in 0..<2 {
                    r.tone.exposureEV = smallest(highest - 2 * maxExposure, highest) { v in
                        probe.measure(r) { $0.exposureEV = v }.map { $0.mean - goal }
                    }
                    r.tone.shadows = smallest(lift, maxShadows) { v in
                        probe.measure(r) { $0.shadows = v }.map { $0.percentile(0.1) - min(darkest, before.percentile(0.1)) }
                    }
                }
            }
        }
        // Whole slider steps, so the numbers read cleanly.
        func rounded(_ v: Float) -> Float { (v * 100).rounded() / 100 + 0 }        // + 0: no "−0"
        r.tone.exposureEV = rounded(r.tone.exposureEV)
        r.tone.highlights = rounded(r.tone.highlights)
        r.tone.shadows = rounded(r.tone.shadows)
        r.tone.levels.master.black = rounded(r.tone.levels.master.black)
        r.tone.levels.master.white = rounded(r.tone.levels.master.white)
        return r
    }

    /// Where `excess`, which grows with the slider, reaches 0: `low` if it is there already, `high`
    /// if it never gets there. Every step costs a render, so instead of halving the range it aims
    /// along a straight line between the ends (false position, Illinois variant).
    private static func smallest(_ low: Float, _ high: Float, excess: (Float) -> Float?) -> Float {
        guard low < high, var fa = excess(low), fa < 0 else { return low }
        guard var fb = excess(high), fb > 0 else { return high }
        var a = low, b = high, kept = 0
        for _ in 0..<12 {
            let x = b - fb * (b - a) / (fb - fa)
            guard let f = excess(x) else { return x }
            if abs(f) < 0.001 || b - a < 0.01 { return x }
            if f > 0 {
                b = x; fb = f
                if kept == 1 { fa /= 2 }
                kept = 1
            } else {
                a = x; fa = f
                if kept == -1 { fb /= 2 }
                kept = -1
            }
        }
        return b
    }

    // MARK: - Measuring

    struct Brightness {
        let mean: Float
        /// The strongest channel's brightness, 99.9th percentile (1 unless asked for).
        let peak: Float
        /// Slightly blurred brightness of all pixels, ascending.
        let sorted: [Float]

        func percentile(_ q: Float) -> Float {
            sorted[min(sorted.count - 1, Int(q * Float(sorted.count)))]
        }
    }

    /// A small copy of the photo in memory, rendered again for every slider position tried.
    private struct Probe {
        let image: CIImage
        let width: Int, height: Int

        init?(_ linear: CIImage) {
            let e = linear.extent
            guard !e.isInfinite, e.width >= 16, e.height >= 16 else { return nil }
            let s = min(1, SmartAuto.edge / max(e.width, e.height))
            let small = s < 1
                ? linear.applyingFilter("CILanczosScaleTransform",
                                        parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1.0])
                : linear
            // Whole pixels only: the partly covered ones at the edge are left out.
            let x0 = small.extent.minX.rounded(.up), y0 = small.extent.minY.rounded(.up)
            let w = small.extent.maxX.rounded(.down) - x0, h = small.extent.maxY.rounded(.down) - y0
            guard w >= 8, h >= 8,
                  let cg = RenderEngine.previewContext.createCGImage(
                    small, from: CGRect(x: x0, y: y0, width: w, height: h), format: .RGBAh,
                    colorSpace: RenderEngine.workingSpace, deferred: false)
            else { return nil }
            image = CIImage(cgImage: cg, options: [.colorSpace: RenderEngine.workingSpace])
            width = cg.width
            height = cg.height
        }

        func measure(_ recipe: EditRecipe, peak: Bool = false,
                     _ change: (inout Tone) -> Void = { _ in }) -> Brightness? {
            let recipe = recipe.afterBlackWhite
            var tone = recipe.tone
            change(&tone)
            // The copy is too small to show noise, so it is its own clean version (smart Shadows).
            let out = Pipeline.curved(Pipeline.toned(image, tone, recipe.paper, wide: recipe.isWide,
                                                     clean: tone.shadows > 0 ? image : nil), recipe.curves)
            let n = width * height
            var px = [Float](repeating: 0, count: n * 4)
            px.withUnsafeMutableBytes {
                RenderEngine.previewContext.render(out, toBitmap: $0.baseAddress!, rowBytes: width * 16,
                                                   bounds: image.extent, format: .RGBAf,
                                                   colorSpace: RenderEngine.workingSpace)
            }
            var y = [Float](repeating: 0, count: n), alpha = y
            px.withUnsafeBufferPointer { p in
                for (c, k) in [Float(0.2126), 0.7152, 0.0722].enumerated() {
                    cblas_saxpy(Int32(n), k, p.baseAddress! + c, 4, &y, 1)
                }
                cblas_scopy(Int32(n), p.baseAddress! + 3, 4, &alpha, 1)
            }
            guard vDSP.sum(y).isFinite else { return nil }
            var top: Float = 1
            if peak {
                let strongest = (0..<n).map { powf(min(max(px[$0 * 4], px[$0 * 4 + 1], px[$0 * 4 + 2], 0), 1), 1 / 2.2) }
                top = blurred(strongest).sorted()[Int(0.999 * Float(n))]
            }
            y = vForce.pow(bases: vDSP.clip(y, to: 0...1), exponents: [Float](repeating: 1 / 2.2, count: n))
            var soft = blurred(y)
            if vDSP.minimum(alpha) < 0.99 {             // empty corners of a straightened photo
                let inside = (0..<n).filter { alpha[$0] >= 0.99 }
                y = inside.map { y[$0] }
                soft = inside.map { soft[$0] }
            }
            guard !y.isEmpty else { return nil }
            vDSP.sort(&soft, sortOrder: .ascending)
            return Brightness(mean: vDSP.mean(y), peak: top, sorted: soft)
        }

        /// Gaussian, σ = 1.5 px: single bright or dark pixels don't decide.
        private func blurred(_ y: [Float]) -> [Float] {
            let line = (-4...4).map { expf(-Float($0 * $0) / 4.5) }
            let sum = line.reduce(0, +)
            let kernel = line.flatMap { a in line.map { a * $0 / (sum * sum) } }
            var source = y, result = y
            let row = width * MemoryLayout<Float>.stride
            source.withUnsafeMutableBufferPointer { s in
                result.withUnsafeMutableBufferPointer { d in
                    var src = vImage_Buffer(data: s.baseAddress!, height: vImagePixelCount(height),
                                            width: vImagePixelCount(width), rowBytes: row)
                    var dst = vImage_Buffer(data: d.baseAddress!, height: vImagePixelCount(height),
                                            width: vImagePixelCount(width), rowBytes: row)
                    _ = vImageConvolve_PlanarF(&src, &dst, nil, 0, 0, kernel, 9, 9, 0,
                                               vImage_Flags(kvImageEdgeExtend))
                }
            }
            return result
        }
    }
}
