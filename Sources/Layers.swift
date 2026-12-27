import CoreGraphics
import CoreImage
import Foundation
import simd

// MARK: - Model

/// Shape of a local-adjustment mask. All points are normalised in SOURCE (as-decoded) image
/// coordinates, y-up — like spots — so a mask stays glued to the film when the frame is later
/// rotated, flipped, straightened or re-cropped.
struct LayerMask: Codable, Equatable {
    enum Kind: String, Codable { case linear, radial }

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
    /// Swap where the adjustment applies (radial: outside instead of inside).
    var invert = false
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
        !hasGain && !hasTone && saturation == 0 && curves.isIdentity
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
                  invert: (try? c.decodeIfPresent(Bool.self, forKey: .invert)) ?? d.invert)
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

    init(geometry: Geometry, sourceSize: CGSize) {
        self.geometry = geometry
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
    static func layerMask(_ layer: AdjustLayer, extent e: CGRect, space: LayerSpace) -> CIImage? {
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
        }
        let g2 = CIVector(x: m.kind == .linear ? 0 : 1, y: m.invert ? 1 : 0,
                          z: CGFloat(max(0, min(1, layer.opacity))), w: 0)
        return Kernels.layerMask.apply(extent: e, arguments: [g0, g1, g2])
    }

    /// Masks of the layers that change something, in order.
    static func activeLayerMasks(_ layers: [AdjustLayer], extent: CGRect,
                                 space: LayerSpace?) -> [(AdjustLayer, CIImage)] {
        guard let space else { return [] }
        return layers.filter(\.isActive).compactMap { l in
            layerMask(l, extent: extent, space: space).map { (l, $0) }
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
    static func maskOverlay(_ image: CIImage, layer: AdjustLayer, space: LayerSpace) -> CIImage {
        var l = layer
        l.opacity = 1
        guard let m = layerMask(l, extent: image.extent, space: space) else { return image }
        return Kernels.maskOverlay.apply(extent: image.extent, arguments: [image, m]) ?? image
    }
}
