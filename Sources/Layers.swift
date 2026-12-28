import CoreGraphics
import CoreImage
import Foundation
import simd

// MARK: - Model

/// Shape of a local-adjustment mask. All points are normalised in SOURCE (as-decoded) image
/// coordinates, y-up — like spots — so a mask stays glued to the film when the frame is later
/// rotated, flipped, straightened or re-cropped.
struct LayerMask: Codable, Equatable {
    /// `full`: the whole picture, to be narrowed by brightness or colour.
    enum Kind: String, Codable { case linear, radial, full }

    var kind: Kind = .linear
    /// Linear: the point of FULL effect. Radial: the centre.
    var a = CGPoint(x: 0.5, y: 0.8)
    /// Linear: the point of ZERO effect (the a→b distance is the fade, like a graduated ND
    /// filter's transition zone). Radial: end of the first semi-axis.
    var b = CGPoint(x: 0.5, y: 0.4)
    /// Radial: second semi-axis length / first (perpendicular in pixel space).
    var ratio: CGFloat = 1
    /// Radial: soft edge as a fraction of the radius (0 = hard, 1 = fades from the centre).
    var feather: Float = 0.5
    /// Swap where the adjustment applies (radial: outside instead of inside; full: everything
    /// but the brightness / colour ranges).
    var invert = false
    /// Further limits, multiplied with the shape.
    var brightness = BrightnessRange()
    var colour = ColourRange()

    var hasRanges: Bool { brightness.enabled || colour.enabled }
}

/// Limits a mask to a range of brightness: 0…1 = black…white as seen after the general exposure
/// and the base curve (L*). 0 and 1 are open ends.
struct BrightnessRange: Codable, Equatable {
    var enabled = false
    var low: Float = 0
    var high: Float = 0.5
    /// Width of the fade outside each end.
    var softness: Float = 0.15

    /// Range of ±10 around a picked brightness.
    mutating func centre(on v: Float) {
        enabled = true
        low = max(v - 0.1, 0)
        high = min(v + 0.1, 1)
    }
}

/// Limits a mask to a range of hues (OkLab, degrees). Greys fade out of it.
struct ColourRange: Codable, Equatable {
    var enabled = false
    /// Centre, 0…360. The default is a blue sky.
    var hue: Float = 250
    /// Full width of the part with full effect.
    var width: Float = 60
    /// Width of the fade on each side.
    var softness: Float = 25

    /// Relative saturation (`MaskSample.saturation`) over which the range fades in.
    static let neutral: ClosedRange<Float> = 0.02...0.05
}

/// Which range of a mask the next click sets.
enum MaskPick { case brightness, colour }

/// One value of `Pipeline.maskSource`, decoded.
struct MaskSample {
    var brightness, hue, saturation: Float

    init(_ v: SIMD3<Float>) {
        brightness = min(max(v.x - 0.5, 0), 1)
        let a = v.y - 0.5, b = v.z - 0.5
        saturation = (a * a + b * b).squareRoot()
        let h = atan2f(b, a) * 180 / .pi
        hue = h < 0 ? h + 360 : h
    }
}

/// One local adjustment: a mask plus the adjustments it carries.
///
/// Exposure / temperature / tint are a per-channel *gain* applied right after the inversion,
/// in linear scene light, before the paper curve and levels — the digital equivalent of
/// burning/dodging and colour filtration under the enlarger. Highlights pushed up or down
/// therefore roll off through the same paper curve as the rest of the print.
/// Highlights, shadows and contrast work in the tone stage, still before the curve; the layer's
/// own tone curve comes after the global one and is faded in through the mask.
/// Saturation is applied later, on the finished colours (OkLab chroma, like Presence).
struct AdjustLayer: Codable, Equatable, Identifiable {
    var id = UUID()
    var name = "Layer"
    var enabled = true
    var opacity: Float = 1
    var mask = LayerMask()
    var exposureEV: Float = 0
    var temperature: Float = 0
    var tint: Float = 0
    var saturation: Float = 0
    /// −1…1 each; highlights / shadows add to the global sliders inside the mask.
    var highlights: Float = 0
    var shadows: Float = 0
    var contrast: Float = 0
    var clarity: Float = 0
    var curves = Curves()

    /// log2 per-channel gain (same maths as the global exposure/WB).
    var logGain: SIMD3<Float> {
        let g = Tone(exposureEV: exposureEV, temperature: temperature, tint: tint).gain
        return SIMD3(log2f(g.x), log2f(g.y), log2f(g.z))
    }
    var hasGain: Bool { exposureEV != 0 || temperature != 0 || tint != 0 }
    var hasTone: Bool { highlights != 0 || shadows != 0 || contrast != 0 }
    var isActive: Bool { enabled && opacity > 0 && !adjustmentsAreDefault }

    var adjustmentsAreDefault: Bool {
        !hasGain && !hasTone && clarity == 0 && saturation == 0 && curves.isIdentity
    }
}

extension LayerMask {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LayerMask()
        self.init(kind: (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? d.kind,
                  a: (try? c.decodeIfPresent(CGPoint.self, forKey: .a)) ?? d.a,
                  b: (try? c.decodeIfPresent(CGPoint.self, forKey: .b)) ?? d.b,
                  ratio: (try? c.decodeIfPresent(CGFloat.self, forKey: .ratio)) ?? d.ratio,
                  feather: (try? c.decodeIfPresent(Float.self, forKey: .feather)) ?? d.feather,
                  invert: (try? c.decodeIfPresent(Bool.self, forKey: .invert)) ?? d.invert,
                  brightness: (try? c.decodeIfPresent(BrightnessRange.self, forKey: .brightness)) ?? d.brightness,
                  colour: (try? c.decodeIfPresent(ColourRange.self, forKey: .colour)) ?? d.colour)
    }
}

extension BrightnessRange {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BrightnessRange()
        self.init(enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled,
                  low: (try? c.decodeIfPresent(Float.self, forKey: .low)) ?? d.low,
                  high: (try? c.decodeIfPresent(Float.self, forKey: .high)) ?? d.high,
                  softness: (try? c.decodeIfPresent(Float.self, forKey: .softness)) ?? d.softness)
    }
}

extension ColourRange {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ColourRange()
        self.init(enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled,
                  hue: (try? c.decodeIfPresent(Float.self, forKey: .hue)) ?? d.hue,
                  width: (try? c.decodeIfPresent(Float.self, forKey: .width)) ?? d.width,
                  softness: (try? c.decodeIfPresent(Float.self, forKey: .softness)) ?? d.softness)
    }
}

extension AdjustLayer {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AdjustLayer()
        self.init(id: (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
                  name: (try? c.decodeIfPresent(String.self, forKey: .name)) ?? d.name,
                  enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled,
                  opacity: (try? c.decodeIfPresent(Float.self, forKey: .opacity)) ?? d.opacity,
                  mask: (try? c.decodeIfPresent(LayerMask.self, forKey: .mask)) ?? d.mask,
                  exposureEV: (try? c.decodeIfPresent(Float.self, forKey: .exposureEV)) ?? d.exposureEV,
                  temperature: (try? c.decodeIfPresent(Float.self, forKey: .temperature)) ?? d.temperature,
                  tint: (try? c.decodeIfPresent(Float.self, forKey: .tint)) ?? d.tint,
                  saturation: (try? c.decodeIfPresent(Float.self, forKey: .saturation)) ?? d.saturation,
                  highlights: (try? c.decodeIfPresent(Float.self, forKey: .highlights)) ?? d.highlights,
                  shadows: (try? c.decodeIfPresent(Float.self, forKey: .shadows)) ?? d.shadows,
                  contrast: (try? c.decodeIfPresent(Float.self, forKey: .contrast)) ?? d.contrast,
                  clarity: (try? c.decodeIfPresent(Float.self, forKey: .clarity)) ?? d.clarity,
                  curves: (try? c.decodeIfPresent(Curves.self, forKey: .curves)) ?? d.curves)
    }

    /// Every adjustment back to zero; name, mask and on/off stay.
    mutating func resetAdjustments() {
        self = AdjustLayer(id: id, name: name, enabled: enabled, mask: mask)
    }
}

// MARK: - Geometry mapping

/// What the renderer needs to place source-space masks on a framed image.
struct LayerSpace {
    var geometry: Geometry
    /// Width / height of the ORIENTED (rotated + flipped) canvas.
    var orientedAspect: CGFloat
    /// Long edge of the uncropped decode in pixels, for radii that must not change with the crop.
    var sourceLongEdge: CGFloat

    init(geometry: Geometry, sourceSize: CGSize) {
        self.geometry = geometry
        sourceLongEdge = max(sourceSize.width, sourceSize.height)
        let odd = ((geometry.quarterTurns % 4) + 4) % 2 == 1
        let w = odd ? sourceSize.height : sourceSize.width
        let h = odd ? sourceSize.width : sourceSize.height
        orientedAspect = w / max(h, 1)
    }

    /// Source-normalised point → pixel position in a framed image with extent `e`.
    /// The whole chain (quarter turns, flip, straighten, crop) is rigid in pixel space, so
    /// distances and right angles in source pixels survive unchanged.
    func pixel(_ s: CGPoint, in e: CGRect) -> CGPoint {
        let f = geometry.framedPoint(fromSource: s, aspect: orientedAspect)
        return CGPoint(x: e.minX + f.x * e.width, y: e.minY + f.y * e.height)
    }
}

// MARK: - Rendering

extension Pipeline {

    /// Greyscale mask (0…1 in R, G, B; alpha 1) of one layer over `extent`, opacity included.
    /// `source`: the `maskSource` picture, needed when the mask has a brightness or colour range.
    static func layerMask(_ layer: AdjustLayer, extent e: CGRect, space: LayerSpace,
                          source: CIImage?) -> CIImage? {
        let m = layer.mask
        let a = space.pixel(m.a, in: e), b = space.pixel(m.b, in: e)
        let g0: CIVector, g1: CIVector
        switch m.kind {
        case .linear:
            g0 = CIVector(x: a.x, y: a.y, z: b.x, w: b.y)
            g1 = CIVector(x: 0, y: 0, z: 0, w: 0)
        case .radial:
            let ax = CGVector(dx: b.x - a.x, dy: b.y - a.y)
            // Perpendicular axis; the sign is irrelevant for an ellipse (mirrored frames too).
            let ay = CGVector(dx: -ax.dy * m.ratio, dy: ax.dx * m.ratio)
            g0 = CIVector(x: a.x, y: a.y, z: ax.dx, w: ax.dy)
            g1 = CIVector(x: ay.dx, y: ay.dy, z: CGFloat(m.feather), w: 0)
        case .full:
            g0 = CIVector(x: 0, y: 0, z: 0, w: 0)
            g1 = g0
        }
        let kind: CGFloat = switch m.kind { case .linear: 0; case .radial: 1; case .full: 2 }
        let g2 = CIVector(x: kind, y: m.invert && m.kind != .full ? 1 : 0,
                          z: CGFloat(max(0, min(1, layer.opacity))), w: 0)
        let shape = Kernels.layerMask.apply(extent: e, arguments: [g0, g1, g2])
        guard m.hasRanges, let source, let shape else { return shape }
        let tones = m.brightness, c = m.colour, rad = Float.pi / 180
        // atan2 in the kernel gives −π…π.
        let hue = c.hue > 180 ? c.hue - 360 : c.hue
        return Kernels.maskRange.apply(extent: e, arguments: [
            shape, source,
            CIVector(x: CGFloat(tones.low), y: CGFloat(tones.high), z: CGFloat(tones.softness),
                     w: tones.enabled ? 1 : 0),
            CIVector(x: CGFloat(hue * rad), y: CGFloat(c.width / 2 * rad), z: CGFloat(c.softness * rad),
                     w: c.enabled ? 1 : 0),
            CIVector(x: CGFloat(ColourRange.neutral.lowerBound), y: CGFloat(ColourRange.neutral.upperBound)),
            NSNumber(value: m.invert && m.kind == .full ? 1 : 0)
        ])
    }

    /// Light blur before measuring, and the window of the edge-aware smoothing: Gaussian σ as
    /// fractions of the uncropped long edge, so preview, 1:1, thumbnails and export agree.
    static let maskBlurSigma: CGFloat = 0.0005
    static let maskSmoothSigma: CGFloat = 0.002
    /// Guided-filter ε: lightness variations well below √ε (≈ 3 of 100) count as noise or texture.
    static let maskSmoothEps: Float = 0.001

    /// What brightness and colour ranges are measured on, from the framed decode: the picture before
    /// tone and layers. General exposure, white balance and base curve count, so the brightness scale is
    /// the visible one; Contrast, Clarity, Highlights, Shadows and everything in layers don't.
    /// Channels: lightness (0…1), then the colour vector, each + 0.5 (`MaskSample` decodes them).
    static func maskSource(_ framed: CIImage, _ r: EditRecipe, _ space: LayerSpace) -> CIImage? {
        let e = framed.extent, p = r.paper, g = r.tone.gain, cdl = p.look.cdl
        func blur(_ i: CIImage, _ fraction: CGFloat) -> CIImage {
            i.clampedToExtent().applyingGaussianBlur(sigma: Double(space.sourceLongEdge * fraction)).cropped(to: e)
        }
        guard let input = Kernels.maskInput.apply(extent: e, arguments: [
            // A negative is blurred before the inversion, like the smaller decodes of the preview
            // and the thumbnails: averaging grain after it gives other colours in dense areas.
            inverted(blur(framed, maskBlurSigma), r),
            CIVector(x: CGFloat(g.x), y: CGFloat(g.y), z: CGFloat(g.z)),
            CIVector(x: p.enabled ? (p.curve == .agx ? 2 : 1) : 0, y: CGFloat(max(p.grade, 0.05)),
                     z: CGFloat(p.lnBlack), w: CGFloat(p.offsetEV * logf(2))),
            CIVector(x: CGFloat(max(p.shoulder, 0.01)), y: CGFloat(max(p.toe, 0.01))),
            CIVector(x: CGFloat(cdl.slope.x), y: CGFloat(cdl.slope.y), z: CGFloat(cdl.slope.z),
                     w: CGFloat(cdl.offset)),
            CIVector(x: CGFloat(cdl.power), y: CGFloat(cdl.saturation))
        ]), let products = Kernels.maskProducts.apply(extent: e, arguments: [input]) else { return nil }
        return Kernels.maskSmooth.apply(extent: e, arguments: [
            input, blur(input, maskSmoothSigma), blur(products, maskSmoothSigma), NSNumber(value: maskSmoothEps)
        ])?.insertingIntermediate()
    }

    /// Masks of the layers that change something, in order.
    static func activeLayerMasks(_ r: EditRecipe, framed: CIImage,
                                 space: LayerSpace?) -> [(AdjustLayer, CIImage)] {
        guard let space else { return [] }
        let active = r.layers.filter(\.isActive)
        let source = active.contains { $0.mask.hasRanges } ? maskSource(framed, r, space) : nil
        return active.compactMap { l in
            layerMask(l, extent: framed.extent, space: space, source: source).map { (l, $0) }
        }
    }

    /// Local per-channel gain in linear light: c · 2^(mask · Δlog2). Multiplicative, so the
    /// order of layers doesn't matter and overlaps simply add in EV.
    static func locallyExposed(_ image: CIImage, _ masks: [(AdjustLayer, CIImage)]) -> CIImage {
        var out = image
        for (l, m) in masks where l.hasGain {
            let g = l.logGain
            out = Kernels.localGain.apply(extent: out.extent, arguments: [
                out, m, CIVector(x: CGFloat(g.x), y: CGFloat(g.y), z: CGFloat(g.z))
            ]) ?? out
        }
        return out
    }

    /// Sum of the layers' highlights / shadows / contrast (R, G, B), each through its mask, for
    /// the tone stage. nil when no layer uses them.
    static func localTone(_ masks: [(AdjustLayer, CIImage)], extent: CGRect) -> CIImage? {
        var out: CIImage?
        for (l, m) in masks where l.hasTone {
            out = Kernels.localAdd.apply(extent: extent, arguments: [
                out ?? CIImage(color: .black).cropped(to: extent), m,
                CIVector(x: CGFloat(l.highlights), y: CGFloat(l.shadows), z: CGFloat(l.contrast))
            ]) ?? out
        }
        return out
    }

    /// Sum of the layers' Clarity (R), each through its mask. nil when no layer uses it.
    static func localClarity(_ masks: [(AdjustLayer, CIImage)], extent: CGRect) -> CIImage? {
        var out: CIImage?
        for (l, m) in masks where l.clarity != 0 {
            out = Kernels.localAdd.apply(extent: extent, arguments: [
                out ?? CIImage(color: .black).cropped(to: extent), m,
                CIVector(x: CGFloat(l.clarity), y: 0, z: 0)
            ]) ?? out
        }
        return out
    }

    /// Layer tone curves, in order, each blended in through its mask.
    static func locallyCurved(_ image: CIImage, _ masks: [(AdjustLayer, CIImage)]) -> CIImage {
        var out = image
        for (l, m) in masks where !l.curves.isIdentity {
            out = Kernels.localBlend.apply(extent: out.extent, arguments: [out, curved(out, l.curves), m]) ?? out
        }
        return out
    }

    /// Local saturation: the Presence kernel, blended in through the mask.
    static func locallySaturated(_ image: CIImage, _ masks: [(AdjustLayer, CIImage)]) -> CIImage {
        var out = image
        for (l, m) in masks where l.saturation != 0 {
            let sat = presenced(out, Presence(saturation: l.saturation, vibrance: 0))
            out = sat.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: m
            ]).cropped(to: out.extent)
        }
        return out
    }

    /// Red mask overlay (Capture One's "Display Mask"), for the selected layer.
    static func maskOverlay(_ image: CIImage, layer: AdjustLayer, space: LayerSpace,
                            source: CIImage?) -> CIImage {
        var l = layer
        l.opacity = 1
        guard let m = layerMask(l, extent: image.extent, space: space, source: source) else { return image }
        return Kernels.maskOverlay.apply(extent: image.extent, arguments: [image, m]) ?? image
    }
}
