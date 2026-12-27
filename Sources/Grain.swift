import CoreImage
import Foundation

/// Film grain for positive (digital) frames, modelled on Ektar. Stored in recipes.
/// Negatives never use it: they bring their own.
struct Grain: Codable, Equatable {
    /// Film format the picture pretends to be: the smaller the frame, the larger the grain in it.
    enum Size: String, Codable, CaseIterable, Identifiable {
        case mm35, mf645
        var id: String { rawValue }
        var title: String { self == .mm35 ? "35 mm" : "645" }
        /// Long side of the film frame in µm.
        var longSide: CGFloat { self == .mm35 ? 36_000 : 56_000 }
    }

    var enabled = false
    /// 1 = the strength measured on Ektar 100.
    var amount: Float = 1
    var size: Size = .mm35

    static let amountRange: ClosedRange<Float> = 0...3
    var isIdentity: Bool { !enabled || amount <= 0 }

    /// Fixed per file, so a photo keeps its grain between sessions, preview and export,
    /// and two photos don't share one pattern.
    static func seed(for url: URL) -> UInt32 {
        url.lastPathComponent.utf8.reduce(2_166_136_261) { ($0 ^ UInt32($1)) &* 16_777_619 } & 0xFFFF
    }
}

extension Grain {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Grain()
        let a = (try? c.decodeIfPresent(Float.self, forKey: .amount)) ?? d.amount
        self.init(enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled,
                  amount: min(max(a, Self.amountRange.lowerBound), Self.amountRange.upperBound),
                  size: (try? c.decodeIfPresent(Size.self, forKey: .size)) ?? d.size)
    }
}

extension Pipeline {
    /// Two sizes of dye clouds (Gaussian σ on film, µm) and their share of the variance,
    /// measured on Ektar 100 scans with the camera's own noise subtracted.
    private static let grainBlobs: [(sigma: CGFloat, share: CGFloat)] = [(5.6, 0.91), (30, 0.09)]

    /// Generated film grain, the last step before the output gamut (so sharpening leaves it alone).
    /// `longEdge`: long side of the whole, uncropped picture in pixels of `image`. Sizes follow the
    /// film frame, so grain looks the same at any resolution, and a crop enlarges it, as on film.
    /// `mono`: one layer for black & white pictures, otherwise three partly correlated ones.
    static func grained(_ image: CIImage, _ g: Grain, longEdge: CGFloat, mono: Bool, seed: UInt32) -> CIImage {
        guard !g.isIdentity, longEdge > 0 else { return image }
        let e = image.extent
        let pixel = g.size.longSide / longEdge              // µm on film per pixel
        let box = pixel * pixel / 12                        // variance of averaging over one pixel
        var fields: [CIImage] = [], weights: [CGFloat] = []
        for (i, blob) in grainBlobs.enumerated() {
            guard let f = grainField(e, sigma: blob.sigma / pixel, seed: seed &+ UInt32(i) &* 65_536) else { return image }
            fields.append(f)
            // Pixels larger than the blobs average them out.
            weights.append(sqrt(blob.share * blob.sigma * blob.sigma / (blob.sigma * blob.sigma + box)))
        }
        return Kernels.grain.apply(extent: e, arguments: [
            image, fields[0], fields[1],
            CIVector(x: weights[0], y: weights[1], z: CGFloat(g.amount), w: mono ? 1 : 0)
        ]) ?? image
    }

    /// Gaussian noise blurred to blobs of `sigma` pixels, brought back to variance 1 (three independent channels).
    private static func grainField(_ e: CGRect, sigma: CGFloat, seed: UInt32) -> CIImage? {
        let r = ceil(3 * sigma)
        let noise = Kernels.grainNoise.apply(
            extent: e.insetBy(dx: -r - 1, dy: -r - 1).integral,
            arguments: [CIVector(x: CGFloat(seed & 0xFFFF), y: CGFloat(seed >> 16))])
        func blur(_ i: CIImage, _ extent: CGRect, _ d: CGVector) -> CIImage? {
            Kernels.grainBlur.apply(extent: extent, roiCallback: { _, rect in
                rect.insetBy(dx: -r * d.dx - 1, dy: -r * d.dy - 1)
            }, arguments: [i, CIVector(x: d.dx, y: d.dy), NSNumber(value: Double(sigma)), NSNumber(value: Double(r))])
        }
        return noise
            .flatMap { blur($0, e.insetBy(dx: 0, dy: -r - 1).integral, CGVector(dx: 1, dy: 0)) }
            .flatMap { blur($0, e, CGVector(dx: 0, dy: 1)) }
    }
}
