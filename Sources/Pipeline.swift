import CoreImage
import Foundation
import simd

/// The processing pipeline as pure functions of (image, recipe). The same code path is used
/// for the preview (scaled decode) and for export (full-res decode); geometry is stored in
/// normalised coordinates so it is resolution-independent.
enum Pipeline {

    // MARK: Geometry

    /// Exact 90° rotations and mirror via integer affine matrices (no resampling), then the
    /// result is moved back to origin (0, 0).
    static func oriented(_ image: CIImage, _ g: Geometry) -> CIImage {
        var t: CGAffineTransform
        switch ((g.quarterTurns % 4) + 4) % 4 {
        case 1: t = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)   // (x,y) → (y, −x)  clockwise
        case 2: t = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)  // 180°
        case 3: t = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)   // (x,y) → (−y, x)  counter-clockwise
        default: t = .identity
        }
        if g.flipHorizontal {
            t = t.concatenating(CGAffineTransform(scaleX: -1, y: 1))
        }
        guard !t.isIdentity else { return image }
        let out = image.transformed(by: t)
        return out.transformed(by: CGAffineTransform(translationX: -out.extent.minX,
                                                     y: -out.extent.minY))
    }

    /// Fine rotation about the centre, kept on the same canvas (corners become transparent;
    /// `Geometry.setStraighten` keeps the crop clear of them).
    static func straightened(_ image: CIImage, _ g: Geometry) -> CIImage {
        guard abs(g.straighten) > 0.001 else { return image }
        let e = image.extent
        let t = CGAffineTransform(translationX: -e.midX, y: -e.midY)
            .concatenating(CGAffineTransform(rotationAngle: CGFloat(g.straighten) * .pi / 180))
            .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY))
        return image.transformed(by: t).cropped(to: e)
    }

    /// Full geometry: 90° turns + flip → straighten → crop.
    static func framed(_ image: CIImage, _ g: Geometry) -> CIImage {
        cropped(straightened(oriented(image, g), g), g)
    }

    /// Spot repair, then full geometry. Spots live in source coordinates, so they are applied
    /// first, on the linear negative.
    static func framed(_ image: CIImage, _ r: EditRecipe) -> CIImage {
        framed(spotted(image, r.spots), r.geometry)
    }

    // MARK: Spots

    /// Clone each spot's source onto it with a feathered edge (55 % solid core), in order, so
    /// later spots can sample already-repaired areas. A disc spot uses one feathered disc; a brush
    /// stroke uses a chain of them along its path, merged with max (a soft round brush).
    static func spotted(_ image: CIImage, _ spots: [Spot]) -> CIImage {
        guard !spots.isEmpty else { return image }
        let e = image.extent
        let longEdge = max(e.width, e.height)
        func px(_ p: CGPoint) -> CGPoint { CGPoint(x: e.minX + p.x * e.width, y: e.minY + p.y * e.height) }
        var out = image
        for s in spots {
            let d = px(s.center), src = px(s.source)
            let r = max(1, s.radius * longEdge)
            let centres = s.isStroke ? Polyline.resample(s.path!.map(px), step: r * 0.35, maxCount: 160) : [d]
            guard let mask = discMask(centres, radius: r) else { continue }
            let patch = out.transformed(by: CGAffineTransform(translationX: d.x - src.x, y: d.y - src.y))
            out = patch.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: out,
                kCIInputMaskImageKey: mask
            ]).cropped(to: e)
        }
        return out
    }

    /// Union (max) of feathered discs: alpha 1 inside 55 % of the radius, falling to 0 at r.
    static func discMask(_ centres: [CGPoint], radius r: CGFloat) -> CIImage? {
        var mask: CIImage?
        for c in centres {
            let box = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
            guard let g = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: c.x, y: c.y),
                "inputRadius0": r * 0.55,
                "inputRadius1": r,
                "inputColor0": CIColor.white,
                "inputColor1": CIColor.clear
            ])?.outputImage?.cropped(to: box) else { continue }
            mask = mask.map { g.applyingFilter("CIMaximumCompositing",
                                               parameters: [kCIInputBackgroundImageKey: $0]) } ?? g
        }
        return mask
    }

    /// Crop rectangle in pixels of an oriented image with the given extent (whole pixels).
    static func cropRect(_ g: Geometry, in extent: CGRect) -> CGRect {
        let c = g.crop.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let r = CGRect(x: extent.minX + c.minX * extent.width,
                       y: extent.minY + c.minY * extent.height,
                       width: c.width * extent.width,
                       height: c.height * extent.height)
        return r.integral.intersection(extent)
    }

    static func cropped(_ image: CIImage, _ g: Geometry) -> CIImage {
        let r = cropRect(g, in: image.extent)
        return image.cropped(to: r)
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
    }

    // MARK: Inversion

    /// Film-base division + density inversion. Returns the input unchanged until a base exists.
    /// Input and output are linear sRGB; the inversion itself runs in `inv.space`.
    static func inverted(_ image: CIImage, _ inv: Inversion) -> CIImage {
        guard let sRGBBase = inv.base else { return image }
        let base = inv.space.convert(sRGBBase)
        let negative = matrix(image, inv.space.fromSRGB)
        let span = simd_max(inv.dWhite - inv.dBlack, SIMD3<Float>(repeating: 0.05))
        let slope = SIMD3<Float>(repeating: inv.range) / span
        let lbp = powf(10, -inv.range)
        guard let positive = Kernels.invert.apply(extent: image.extent, arguments: [
            negative,
            CIVector(x: CGFloat(base.x), y: CGFloat(base.y), z: CGFloat(base.z)),
            CIVector(x: CGFloat(inv.dWhite.x), y: CGFloat(inv.dWhite.y), z: CGFloat(inv.dWhite.z)),
            CIVector(x: CGFloat(slope.x), y: CGFloat(slope.y), z: CGFloat(slope.z)),
            NSNumber(value: lbp)
        ]) else { return image }
        return matrix(positive, inv.space.toSRGB)
    }

    /// 3 × 3 colour matrix on linear values, unclamped (nil = unchanged).
    static func matrix(_ image: CIImage, _ rows: [SIMD3<Float>]?) -> CIImage {
        guard let rows else { return image }
        func v(_ r: SIMD3<Float>) -> CIVector { CIVector(x: CGFloat(r.x), y: CGFloat(r.y), z: CGFloat(r.z), w: 0) }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": v(rows[0]), "inputGVector": v(rows[1]), "inputBVector": v(rows[2])])
    }

    /// The positive before tone: the inversion for a negative, the decode itself for a
    /// positive (digital) frame.
    static func inverted(_ image: CIImage, _ r: EditRecipe) -> CIImage {
        r.isPositive ? image : inverted(image, r.inversion)
    }

    // MARK: Tone

    /// Exposure/WB gain → highlights/shadows → clarity → contrast → optional paper (base) curve → levels, in one kernel.
    /// `clean`: noise-free copy of `image` (ShadowCleaner) → raised Shadows use the smart lift.
    static func toned(_ image: CIImage, _ t: Tone, _ p: Paper = Paper(), wide: Bool = false,
                      local: CIImage? = nil, localClarity: CIImage? = nil,
                      clean: CIImage? = nil) -> CIImage {
        guard t != Tone() || p.enabled || local != nil || localClarity != nil else { return image }
        let l = t.levels
        func v3(_ a: Float, _ b: Float, _ c: Float) -> CIVector {
            CIVector(x: CGFloat(a), y: CGFloat(b), z: CGFloat(c))
        }
        let g = t.gain
        let cdl = p.look.cdl
        let guide = (t.highlights != 0 || t.shadows != 0 || local != nil) ? toneGuide(clean ?? image, gain: g) : identityGuide(image.extent)
        let fine = t.clarity != 0 || localClarity != nil
            ? clarityGuide(clean ?? image, gain: g, local: localClarity) : nil
        return Kernels.tone.apply(extent: image.extent, arguments: [
            image,
            guide,
            v3(g.x, g.y, g.z),
            v3(l.red.black, l.green.black, l.blue.black),
            v3(l.red.white, l.green.white, l.blue.white),
            v3(max(l.red.gamma, 0.01), max(l.green.gamma, 0.01), max(l.blue.gamma, 0.01)),
            v3(l.master.black, l.master.white, max(l.master.gamma, 0.01)),
            CIVector(x: p.enabled ? (p.curve == .agx ? 2 : 1) : 0, y: CGFloat(max(p.grade, 0.05)),
                     z: CGFloat(p.lnBlack), w: CGFloat(p.offsetEV * logf(2))),
            CIVector(x: CGFloat(max(p.shoulder, 0.01)), y: CGFloat(max(p.toe, 0.01))),
            v3(t.highlights, t.shadows, t.contrast),
            CIVector(x: CGFloat(cdl.slope.x), y: CGFloat(cdl.slope.y), z: CGFloat(cdl.slope.z),
                     w: CGFloat(cdl.offset)),
            CIVector(x: CGFloat(cdl.power), y: CGFloat(cdl.saturation)),
            CIVector(x: wide ? 1 : 0, y: CGFloat(highlightSlope(gain: g) - 1)),
            local ?? CIImage(color: .black).cropped(to: image.extent),
            clean ?? image,
            NSNumber(value: clean == nil ? 0 : 1),
            fine ?? identityGuide(image.extent),
            NSNumber(value: fine == nil ? 0 : t.clarity)
        ]) ?? image
    }

    /// Slope of the new highlight roll-off at −100, above mid-grey (EV out per EV in): sensor
    /// white (≈ 1.0 in the decode, so its place follows from the exposure alone, no measuring)
    /// comes down to +1 EV, which the base curve shows well clear of white (≈ 60 % linear). Never gentler than for
    /// an unchanged exposure, so the slider also works on darkened frames.
    static func highlightSlope(gain: SIMD3<Float>) -> Float {
        let y = max(simd_dot(gain, SIMD3<Float>(0.2126, 0.7152, 0.0722)), 1e-4)
        return 1 / max(log2f(y / 0.18), 2.5)
    }

    /// Size of the local Highlights / Shadows brightness map: Gaussian σ as a fraction of the
    /// image's long edge (relative, so preview, loupe, thumbnails and export agree).
    static let toneGuideSigma: CGFloat = 0.015
    /// Guided-filter ε in EV²: brightness variations well below ≈ √ε EV count as texture
    /// (kept), larger ones as edges (the map follows them, so no halos).
    static let toneGuideEps: Float = 0.05

    /// Coefficients (r = a̅, g = b̅) of a self-guided filter on log luminance, for `negTone`'s local
    /// Highlights / Shadows: base = a̅ · ev + b̅ is an edge-aware, smooth brightness map.
    /// Two Gaussian blurs of opaque images; frame edges are clamped so they don't darken.
    static func toneGuide(_ image: CIImage, gain: SIMD3<Float>, size: CGFloat = toneGuideSigma,
                          eps: Float = toneGuideEps) -> CIImage {
        let e = image.extent
        let sigma = Double(max(e.width, e.height) * size)
        guard sigma >= 0.5 else { return identityGuide(e) }
        let g = CIVector(x: CGFloat(gain.x), y: CGFloat(gain.y), z: CGFloat(gain.z))
        // The map is so smooth that a quarter of the size is enough, at a fraction of the time.
        // Small pictures (thumbnails) stay at full size.
        let small = max(e.width, e.height) >= 1600
        let k: CGFloat = small ? 4 : 1
        let work = small ? CGRect(x: 0, y: 0, width: (e.width / k).rounded(.up), height: (e.height / k).rounded(.up)) : e
        let ev = small
            ? Kernels.toneGuideDown.apply(extent: work, roiCallback: { _, r in
                CGRect(x: e.minX + r.minX * k, y: e.minY + r.minY * k, width: r.width * k, height: r.height * k)
                    .insetBy(dx: -1, dy: -1)
              }, arguments: [image.clampedToExtent(), g, CIVector(x: e.minX, y: e.minY)])
            : Kernels.toneGuide.apply(extent: e, arguments: [image, g])
        func blur(_ i: CIImage) -> CIImage {
            i.clampedToExtent().applyingGaussianBlur(sigma: sigma / Double(k)).cropped(to: work)
        }
        guard let ev, let coef = Kernels.toneCoef.apply(extent: work, arguments: [blur(ev), NSNumber(value: eps)])
        else { return identityGuide(e) }
        guard small else { return blur(coef) }
        return blur(coef).clampedToExtent()
            .transformed(by: CGAffineTransform(a: k, b: 0, c: 0, d: k, tx: e.minX, ty: e.minY))
            .cropped(to: e)
    }

    /// Clarity works on features up to about these sizes (σ as a fraction of the long edge), and
    /// takes brightness steps well above √ε ≈ 0.3 EV for edges, which it leaves alone.
    static let claritySigmas: (large: CGFloat, small: CGFloat) = (0.02, 0.005)
    static let clarityEps: Float = 0.1

    /// Brightness map for Clarity, plus the layers' amount (`local`) in its blue channel.
    static func clarityGuide(_ image: CIImage, gain: SIMD3<Float>, local: CIImage?) -> CIImage? {
        Kernels.clarityGuide.apply(extent: image.extent, arguments: [
            toneGuide(image, gain: gain, size: claritySigmas.large, eps: clarityEps),
            toneGuide(image, gain: gain, size: claritySigmas.small, eps: clarityEps),
            local ?? CIImage(color: .black).cropped(to: image.extent)
        ])
    }

    /// a = 1, b = 0: the brightness map is the pixel itself (global behaviour).
    static func identityGuide(_ extent: CGRect) -> CIImage {
        CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
    }

    // MARK: Curves

    /// Master ∘ channel tone curves on γ 2.2 values, after levels. Skipped when identity.
    static func curved(_ image: CIImage, _ c: Curves) -> CIImage {
        guard !c.isIdentity else { return image }
        let lut = CurveLUT.image(c)
        let lutExtent = lut.extent
        return Kernels.curves.apply(
            extent: image.extent,
            roiCallback: { index, rect in index == 0 ? rect : lutExtent },
            arguments: [image, lut, Float(CurveLUT.size)]
        ) ?? image
    }

    // MARK: Colour mixer

    static func colorMixed(_ image: CIImage, _ m: ColorMix, wide: Bool = false) -> CIImage {
        guard !m.isIdentity else { return image }
        let m = m.sanitized
        func v4(_ a: [Float], _ o: Int) -> CIVector {
            CIVector(x: CGFloat(a[o]), y: CGFloat(a[o + 1]), z: CGFloat(a[o + 2]), w: CGFloat(a[o + 3]))
        }
        return Kernels.colorMix.apply(extent: image.extent, arguments: [
            image,
            v4(m.hue, 0), v4(m.hue, 4),
            v4(m.saturation, 0), v4(m.saturation, 4),
            v4(m.luminance, 0), v4(m.luminance, 4), NSNumber(value: wide ? 1 : 0)
        ]) ?? image
    }

    // MARK: Presence

    /// Global saturation / vibrance (OkLab). Skipped when neutral.
    static func presenced(_ image: CIImage, _ p: Presence) -> CIImage {
        guard !p.isIdentity else { return image }
        return Kernels.presence.apply(extent: image.extent, arguments: [
            image, NSNumber(value: p.saturation), NSNumber(value: p.vibrance)
        ]) ?? image
    }

    // MARK: Sharpen

    /// Luminance-only unsharp mask on γ 2.2 values (see `negSharpen`).
    /// `detailScale` = pixels of `image` per full-resolution scan pixel (1 for the full-res loupe
    /// and export, the decode scale for the preview); the radius is scaled by it so the preview
    /// approximates what the export will do. ≤ 0 skips sharpening.
    static func sharpened(_ image: CIImage, _ s: Sharpen, detailScale: CGFloat) -> CIImage {
        guard !s.isIdentity, detailScale > 0 else { return image }
        let sigma = CGFloat(s.radius) * detailScale
        guard sigma >= 0.1 else { return image }                 // below this the blur is a no-op
        let e = image.extent
        guard let luma = Kernels.sharpLuma.apply(extent: e, arguments: [image]) else { return image }
        // Clamp before blurring so the frame edges aren't darkened by transparent pixels.
        let blurred = luma.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(sigma))
            .cropped(to: e)
        return Kernels.sharpen.apply(extent: e, arguments: [
            image, blurred, NSNumber(value: s.amount), NSNumber(value: s.threshold / 255)
        ]) ?? image
    }

    /// Everything after geometry: inversion (skipped for positive frames) → black & white mix (when on) → tone (gain, paper, levels) → curves → colour mixer
    /// → presence → sharpen. The mixer runs before presence so its per-colour luminance still sees
    /// colour when Saturation −100 turns the image black & white (B&W channel mixing).
    /// Sharpening comes on the finished tones, so contrast changes don't re-shape its halos; film
    /// grain (positive frames) after it, so it isn't sharpened.
    ///
    /// Local adjustment layers (when `sourceSize` is given — the size of the decode `framed` was
    /// made from, needed to place source-space masks): their gain right after the inversion, in
    /// linear light before the paper curve; their highlights / shadows / contrast inside the tone
    /// stage; their curves after the global ones; their saturation after presence.
    ///
    /// Wide-gamut frames (`EditRecipe.isWide`) end with a soft fit into the colour space of
    /// `output`, so the preview shows what that export will contain.
    ///
    /// `clean`: the ShadowCleaner copy of the same decode, framed the same way. Until it is ready the
    /// smart Shadows work on the picture itself, with its noise.
    static func positive(_ framed: CIImage, _ r: EditRecipe, detailScale: CGFloat,
                         sourceSize: CGSize? = nil, clean: CIImage? = nil, grainSeed: UInt32 = 0,
                         output: ExportSettings.Format) -> CIImage {
        let linear = inverted(framed, r)
        // Brightness / colour ranges are measured here, before any layer, and one mask serves the
        // picture and its clean copy, so a layer's own sliders never move its mask.
        let measured = activeLayerMasks(r, framed: framed,
                                        space: sourceSize.map { LayerSpace(geometry: r.geometry, sourceSize: $0) })
        let lit = locallyExposed(linear, measured)
        let colours = blackWhiteColours(lit, r, sourceSize: sourceSize)
        let exposed = blackWhite(lit, r, colours: colours)
        let quiet = r.liftsShadows
            ? clean.map { blackWhite(locallyExposed($0, measured), r, colours: colours) } ?? exposed : nil
        // From here on a black & white picture is grey: no colour or single-channel adjustments.
        let mono = r.isBlackWhite || r.presence.saturation <= -0.995
        let masks = !r.isBlackWhite ? measured : measured.map { layer, mask in
            var layer = layer
            layer.saturation = 0
            layer.curves = Curves(master: layer.curves.master)
            return (layer, mask)
        }
        let r = r.afterBlackWhite
        let toned = locallySaturated(
            presenced(colorMixed(locallyCurved(curved(toned(exposed, r.tone, r.paper, wide: r.isWide,
                                                                local: localTone(masks, extent: framed.extent),
                                                                localClarity: localClarity(masks, extent: framed.extent),
                                                                clean: quiet),
                                                          r.curves), masks),
                                 r.color, wide: r.isWide), r.paper.presence(r.presence)),
            masks)
            .cropped(to: framed.extent)     // nothing outside the frame, ever
        let sharp = sharpened(toned, r.sharpen, detailScale: detailScale)
        // Not in thumbnails and the reference (detailScale 0): far too small to see there.
        let size = sourceSize ?? framed.extent.size
        let grainy = r.isPositive && detailScale > 0
            ? grained(sharp, r.grain, longEdge: max(size.width, size.height),
                      mono: mono, seed: grainSeed)
            : sharp
        return r.isWide ? gamutFitted(grainy, to: output) : grainy
    }

    // MARK: Output gamut

    /// Linear sRGB → linear output primaries, as rows (all D65).
    private static func outputRows(_ format: ExportSettings.Format) -> [SIMD3<Float>] {
        switch format {
        case .tiff16: [SIMD3(0.7152, 0.2848, 0), SIMD3(0, 1, 0), SIMD3(0, 0.0412, 0.9588)]   // Adobe RGB
        case .jpeg: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        }
    }

    static func gamutFitted(_ image: CIImage, to format: ExportSettings.Format) -> CIImage {
        let m = simd_float3x3(rows: outputRows(format)), inv = m.inverse
        func rows(_ m: simd_float3x3) -> [CIVector] {
            let t = m.transpose
            return [t.columns.0, t.columns.1, t.columns.2].map {
                CIVector(x: CGFloat($0.x), y: CGFloat($0.y), z: CGFloat($0.z))
            }
        }
        let yw = SIMD3<Float>(0.2126, 0.7152, 0.0722) * inv        // luminance of the output primaries
        return Kernels.gamutFit.apply(extent: image.extent, arguments: [image] + rows(m) + rows(inv)
            + [CIVector(x: CGFloat(yw.x), y: CGFloat(yw.y), z: CGFloat(yw.z))]) ?? image
    }

    // MARK: Clipping overlay

    /// Paints pixels that will clip in the export: red = highlights, blue = shadows, magenta =
    /// both. Tested in the export's own primaries (Adobe RGB for TIFF, sRGB for JPEG), so
    /// saturated colours outside that gamut show too. Limits are the 8-bit-equivalent black /
    /// white of the output encoding (what prints or displays as pure black / white), even for
    /// 16-bit TIFF — a value of 0.4/65535 is still black on paper.
    static func clipWarning(_ image: CIImage, format: ExportSettings.Format) -> CIImage {
        let rows: [CIVector]
        let lim: CIVector
        switch format {
        case .tiff16:
            // Linear sRGB → linear Adobe RGB (1998), both D65. Encoding γ = 563/256.
            rows = [CIVector(x: 0.7152, y: 0.2848, z: 0),
                    CIVector(x: 0, y: 1, z: 0),
                    CIVector(x: 0, y: 0.0412, z: 0.9588)]
            let g = 563.0 / 256.0
            lim = CIVector(x: pow(0.5 / 255, g), y: pow(254.5 / 255, g))
        case .jpeg:
            // Same primaries; sRGB piecewise transfer curve.
            rows = [CIVector(x: 1, y: 0, z: 0), CIVector(x: 0, y: 1, z: 0), CIVector(x: 0, y: 0, z: 1)]
            lim = CIVector(x: (0.5 / 255) / 12.92, y: pow((254.5 / 255 + 0.055) / 1.055, 2.4))
        }
        return Kernels.clip.apply(extent: image.extent,
                                  arguments: [image, rows[0], rows[1], rows[2], lim]) ?? image
    }

    /// Output size in pixels of a full-resolution render.
    static func outputSize(nativeSize: CGSize, _ g: Geometry) -> CGSize {
        let swapped = g.quarterTurns % 2 == 1
        let w = swapped ? nativeSize.height : nativeSize.width
        let h = swapped ? nativeSize.width : nativeSize.height
        return cropRect(g, in: CGRect(x: 0, y: 0, width: w, height: h)).size
    }
}

/// Polyline helpers (any consistent 2-D coordinates, e.g. pixels).
enum Polyline {
    /// Evenly spaced points along the polyline, both ends included, at most `maxCount`.
    static func resample(_ pts: [CGPoint], step: CGFloat, maxCount: Int) -> [CGPoint] {
        guard pts.count > 1 else { return pts }
        var segs: [CGFloat] = []
        for i in 1..<pts.count { segs.append(hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y)) }
        let total = segs.reduce(0, +)
        guard total > 0 else { return [pts[0]] }
        let n = min(max(maxCount - 1, 1), max(1, Int((total / max(step, 0.5)).rounded(.up))))
        let st = total / CGFloat(n)
        var out = [pts[0]]
        var seg = 0, segStart: CGFloat = 0
        for k in 1...n {
            let target = CGFloat(k) * st
            while seg < segs.count - 1 && segStart + segs[seg] < target { segStart += segs[seg]; seg += 1 }
            let t = segs[seg] > 0 ? min(max((target - segStart) / segs[seg], 0), 1) : 0
            let a = pts[seg], b = pts[seg + 1]
            out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
        return out
    }

    static func length(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count > 1 else { return 0 }
        return (1..<pts.count).reduce(0) { $0 + hypot(pts[$1].x - pts[$1 - 1].x, pts[$1].y - pts[$1 - 1].y) }
    }

    /// Shortest distance from `p` to the polyline.
    static func distance(_ p: CGPoint, to pts: [CGPoint]) -> CGFloat {
        guard let first = pts.first else { return .infinity }
        guard pts.count > 1 else { return hypot(p.x - first.x, p.y - first.y) }
        var best = CGFloat.infinity
        for i in 1..<pts.count {
            let a = pts[i - 1], b = pts[i]
            let vx = b.x - a.x, vy = b.y - a.y
            let l2 = vx * vx + vy * vy
            let t = l2 > 0 ? min(max(((p.x - a.x) * vx + (p.y - a.y) * vy) / l2, 0), 1) : 0
            best = min(best, hypot(p.x - (a.x + t * vx), p.y - (a.y + t * vy)))
        }
        return best
    }
}

/// Aspect-fit layout shared by the Metal preview (pixels) and SwiftUI overlays (points),
/// so overlays line up exactly with the rendered image.
enum FitLayout {
    static let padding: CGFloat = 20

    /// `zoom` ≤ 1 shows the picture smaller than fit (to judge the overall look).
    static func fitRect(content: CGSize, in container: CGSize, zoom: CGFloat = 1,
                        padding: CGFloat = padding) -> CGRect {
        let availW = max(container.width - 2 * padding, 1)
        let availH = max(container.height - 2 * padding, 1)
        guard content.width > 0, content.height > 0 else { return .zero }
        let s = min(availW / content.width, availH / content.height) * zoom
        let w = content.width * s, h = content.height * s
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }

    /// Normalised y-up rect → SwiftUI (y-down) rect inside `fit`.
    static func viewRect(normalized r: CGRect, fit: CGRect) -> CGRect {
        CGRect(x: fit.minX + r.minX * fit.width,
               y: fit.minY + (1 - r.maxY) * fit.height,
               width: r.width * fit.width,
               height: r.height * fit.height)
    }

    /// SwiftUI (y-down) rect → normalised y-up rect, clamped to the unit square.
    static func normalizedRect(view r: CGRect, fit: CGRect) -> CGRect {
        guard fit.width > 0, fit.height > 0 else { return .zero }
        let n = CGRect(x: (r.minX - fit.minX) / fit.width,
                       y: 1 - (r.maxY - fit.minY) / fit.height,
                       width: r.width / fit.width,
                       height: r.height / fit.height)
        return n.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

/// Compiled Core Image kernels from NegKernels.metal (built into default.metallib).
enum Kernels {
    static let invert: CIColorKernel = load("negInvert")
    static let tone: CIColorKernel = load("negTone")
    static let toneGuide: CIColorKernel = load("negToneGuide")
    static let toneGuideDown: CIKernel = loadGeneral("negToneGuideDown")
    static let toneCoef: CIColorKernel = load("negToneCoef")
    static let colorMix: CIColorKernel = load("negColorMix")
    static let blackWhite: CIColorKernel = load("negBlackWhite")
    static let presence: CIColorKernel = load("negPresence")
    static let curves: CIKernel = loadGeneral("negCurves")
    static let clip: CIColorKernel = load("negClip")
    static let gamutFit: CIColorKernel = load("negGamutFit")
    static let sharpLuma: CIColorKernel = load("negSharpLuma")
    static let sharpen: CIColorKernel = load("negSharpen")
    static let grainNoise: CIColorKernel = load("negGrainNoise")
    static let grainBlur: CIKernel = loadGeneral("negGrainBlur")
    static let grain: CIColorKernel = load("negGrain")
    static let layerMask: CIColorKernel = load("negLayerMask")
    static let maskInput: CIColorKernel = load("negMaskInput")
    static let maskProducts: CIColorKernel = load("negMaskProducts")
    static let maskSmooth: CIColorKernel = load("negMaskSmooth")
    static let maskRange: CIColorKernel = load("negMaskRange")
    static let localGain: CIColorKernel = load("negLocalGain")
    static let panoWarp: CIKernel = loadGeneral("negPanoWarp")
    static let panoDetail: CIColorKernel = load("negPanoDetail")
    static let panoTones: CIColorKernel = load("negPanoTones")
    static let panoMerge: CIColorKernel = load("negPanoMerge")
    static let clarityGuide: CIColorKernel = load("negClarityGuide")
    static let localAdd: CIColorKernel = load("negLocalAdd")
    static let localBlend: CIColorKernel = load("negLocalBlend")
    static let maskOverlay: CIColorKernel = load("negMaskOverlay")
    static let shadowSplit: CIColorKernel = load("negShadowSplit")
    static let shadowDown: CIKernel = loadGeneral("negShadowDown")
    static let shadowPower: CIKernel = loadGeneral("negShadowPower")
    static let shadowShrink: CIKernel = loadGeneral("negShadowShrink")
    static let shadowJoin: CIColorKernel = load("negShadowJoin")
    static let fringeFix: CIKernel = loadGeneral("negFringeFix")
    static let fringeLog: CIColorKernel = load("negFringeLog")
    static let fringeBand: CIColorKernel = load("negFringeBand")
    static let fringeMask: CIColorKernel = load("negFringeMask")

    private static func loadGeneral(_ name: String) -> CIKernel {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
              let data = try? Data(contentsOf: url) else {
            fatalError("default.metallib missing — is NegKernels.metal in the target?")
        }
        do {
            return try CIKernel(functionName: name, fromMetalLibraryData: data)
        } catch {
            fatalError("Can't load kernel \(name): \(error)")
        }
    }

    private static func load(_ name: String) -> CIColorKernel {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib"),
              let data = try? Data(contentsOf: url) else {
            fatalError("default.metallib missing — is NegKernels.metal in the target?")
        }
        do {
            return try CIColorKernel(functionName: name, fromMetalLibraryData: data)
        } catch {
            fatalError("Can't load kernel \(name): \(error)")
        }
    }
}
