import CoreGraphics
import CoreImage
import Foundation
import simd

// MARK: - Roll file

/// The film base for the whole roll, sampled once on one frame. Light source, film stock and
/// decode settings are fixed per roll, so the base is too. Frames without a base sample of
/// their own use it.
struct RollBase: Codable, Equatable {
    /// File name of the frame it was sampled on.
    var frame: String
    /// Sample area, normalised in that frame's SOURCE coordinates (y-up).
    var rect: CGRect
    /// Linear RGB of the base, valid for `decode` only (re-measured when the decode changes).
    var rgb: SIMD3<Float>
    var decode: DecodeSettings
}

/// One frame's own black/white densities (0.3 % / 99.7 %), as measured by the roll analysis.
struct FramePoints: Codable, Equatable {
    var black: SIMD3<Float>
    var white: SIMD3<Float>
}

/// How a frame's density range sits against the roll's: a hint for scanning and editing,
/// never applied automatically.
enum FrameExposure: Equatable {
    /// Highlights far denser than the roll's white, or no thin shadows at all: overexposed
    /// in camera. Blue highlights are often at the scan's noise floor; bracket the scan.
    case dense
    /// Every channel's highlights well below the roll's white: underexposed or flat light.
    case thin

    var label: String {
        switch self {
        case .dense: "Dense"
        case .thin: "Thin"
        }
    }

    var help: String {
        switch self {
        case .dense: "Dense negative (overexposed in camera): highlights well above the roll's white point. Expect clipped or noisy blue highlights; scan it again at +1.5 EV if it matters."
        case .thin: "Thin negative (underexposed or flat light): highlights well below the roll's white point. May need more exposure or contrast."
        }
    }
}

/// Roll density points. Each frame is measured on its own (0.3 % / 99.7 %), then combined
/// per channel: white = median of the frames' whites, black = lower quartile of their blacks.
///
/// Why not one pooled histogram: a couple of heavily overexposed frames (snow) put their dense
/// highlights, often blue at the sensor's noise floor, straight into the pooled 99.7 %, which
/// lifted the roll's blue white by ~0.45 D and turned every normal frame's highlights yellow.
/// A median ignores such outliers. Black uses the lower quartile instead: a frame with no deep
/// shadows (snow, fog) has a high black, but frames that do have shadows share the film's
/// real base + fog, so the lower part of the distribution is the meaningful one.
struct RollAnalysis: Codable, Equatable {
    var dBlack: SIMD3<Float>
    var dWhite: SIMD3<Float>
    /// Frame file name → fingerprint of the inputs it was measured with (staleness check).
    var frames: [String: String]
    var date: Date
    /// Each analysed frame's own points (nil in analyses saved before 1.3).
    var framePoints: [String: FramePoints]?
    /// Where the roll's greys lie in density space; Roll colour takes its balance from it. nil in
    /// analyses saved before 1.4 (they keep the old median method until re-analysed) and when too
    /// few frames contain grey.
    var neutral: NeutralAxis?
    /// The same measurements in Rec. 2020 primaries, for frames inverted there. The fields above
    /// are in sRGB. nil in analyses saved before 1.4.
    var wide: Wide?

    struct Wide: Codable, Equatable {
        var dBlack: SIMD3<Float>
        var dWhite: SIMD3<Float>
        var neutral: NeutralAxis?
    }

    /// The analysis with its densities in `space`; nil if it wasn't measured there.
    func inSpace(_ space: InversionSpace) -> RollAnalysis? {
        guard space == .rec2020 else { return self }
        guard let wide else { return nil }
        var a = self
        a.dBlack = wide.dBlack
        a.dWhite = wide.dWhite
        a.neutral = wide.neutral
        return a
    }

    /// White more than this above the roll's in any channel → dense.
    static let denseWhiteMargin: Float = 0.25
    /// Black more than this above the roll's in every channel → dense (no shadows at all).
    static let denseBlackMargin: Float = 0.30
    /// White more than this below the roll's in every channel → thin.
    static let thinWhiteMargin: Float = 0.12

    /// Combine per-frame points into roll points (see the type comment).
    static func combine(_ pts: [FramePoints]) -> (black: SIMD3<Float>, white: SIMD3<Float>)? {
        guard !pts.isEmpty else { return nil }
        var black = SIMD3<Float>(repeating: 0), white = SIMD3<Float>(repeating: 1)
        for c in 0..<3 {
            black[c] = quantile(pts.map { $0.black[c] }, 0.25)
            white[c] = max(quantile(pts.map { $0.white[c] }, 0.5), black[c] + 0.05)
        }
        return (black, white)
    }

    /// Linear-interpolated quantile (q in 0…1) of a non-empty list.
    private static func quantile(_ v: [Float], _ q: Float) -> Float {
        let s = v.sorted()
        let pos = q * Float(s.count - 1)
        let i = Int(pos.rounded(.down))
        let t = pos - Float(i)
        return i + 1 < s.count ? s[i] + (s[i + 1] - s[i]) * t : s[i]
    }

    /// Exposure flag of an analysed frame, or nil when it is normal or wasn't analysed.
    func exposure(of name: String) -> FrameExposure? {
        guard let p = framePoints?[name] else { return nil }
        let dw = p.white - dWhite
        let db = p.black - dBlack
        if dw.max() > Self.denseWhiteMargin || db.min() > Self.denseBlackMargin { return .dense }
        if dw.max() < -Self.thinWhiteMargin { return .thin }
        return nil
    }

    struct Flagged: Identifiable {
        let name: String
        let exposure: FrameExposure
        var id: String { name }
    }

    /// Analysed frames carrying a flag, sorted by name.
    var flagged: [Flagged] {
        (framePoints ?? [:]).keys.sorted().compactMap { n in exposure(of: n).map { Flagged(name: n, exposure: $0) } }
    }
}

/// `<roll folder>/NegConv Roll.json`.
struct RollFile: Codable {
    var app = "NegConv"
    var version = 1
    var decode: DecodeSettings
    var base: RollBase?
    var excluded: [String] = []
    var analysis: RollAnalysis?
    /// File name of the reference frame (C5), if one is pinned.
    var reference: String?
    /// File names flagged as picks.
    var picked: [String] = []
    /// Analog shooting data for the whole roll (camera, film, ISO, …).
    var metadata: RollMetadata?

    init(decode: DecodeSettings, base: RollBase?, excluded: [String], analysis: RollAnalysis?,
         reference: String?, picked: [String] = [], metadata: RollMetadata?) {
        self.decode = decode
        self.base = base
        self.excluded = excluded
        self.analysis = analysis
        self.reference = reference
        self.picked = picked
        self.metadata = metadata
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        decode = (try? c.decodeIfPresent(DecodeSettings.self, forKey: .decode)) ?? DecodeSettings()
        base = try? c.decodeIfPresent(RollBase.self, forKey: .base)
        excluded = (try? c.decodeIfPresent([String].self, forKey: .excluded)) ?? []
        analysis = try? c.decodeIfPresent(RollAnalysis.self, forKey: .analysis)
        reference = try? c.decodeIfPresent(String.self, forKey: .reference)
        picked = (try? c.decodeIfPresent([String].self, forKey: .picked)) ?? []
        metadata = try? c.decodeIfPresent(RollMetadata.self, forKey: .metadata)
    }
}

enum RollStore {
    static func url(for folder: URL) -> URL {
        folder.appendingPathComponent("NegConv Roll.json")
    }

    static func load(folder: URL) -> RollFile? {
        guard let data = try? Data(contentsOf: url(for: folder)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(RollFile.self, from: data)
    }

    static func save(_ file: RollFile, folder: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(file).write(to: url(for: folder), options: .atomic)
    }
}

// MARK: - Density histograms

/// Per-channel density histogram, each channel normalised to sum 1.
struct DensityHistogram {
    static let bins = 2048
    static let dMin: Float = -0.25
    static let dMax: Float = 3.75          // ≈ 0.002 D per bin

    var counts: [[Float]] = Array(repeating: Array(repeating: 0, count: bins), count: 3)

    /// Mean of several histograms: every frame weighs the same, whatever its crop size.
    static func pooled(_ hs: [DensityHistogram]) -> DensityHistogram? {
        guard !hs.isEmpty else { return nil }
        var out = DensityHistogram()
        let k = 1 / Float(hs.count)
        for h in hs {
            for c in 0..<3 {
                for b in 0..<bins { out.counts[c][b] += h.counts[c][b] * k }
            }
        }
        return out
    }

    /// Density at cumulative `fraction`, linearly interpolated inside the bin.
    func percentile(_ fraction: Float, channel c: Int) -> Float {
        let width = (Self.dMax - Self.dMin) / Float(Self.bins)
        var cum: Float = 0
        for b in 0..<Self.bins {
            let v = counts[c][b]
            if v > 0, cum + v >= fraction {
                let t = (fraction - cum) / v
                return Self.dMin + (Float(b) + t) * width
            }
            cum += v
        }
        return Self.dMax
    }

    /// (dBlack, dWhite) with the same 0.3 % / 99.7 % rule and flat-frame guard as
    /// `Analyzer.densityPoints`.
    func points(low: Float = 0.003, high: Float = 0.997) -> (black: SIMD3<Float>, white: SIMD3<Float>) {
        var black = SIMD3<Float>(repeating: 0), white = SIMD3<Float>(repeating: 1)
        for c in 0..<3 {
            black[c] = percentile(low, channel: c)
            white[c] = max(percentile(high, channel: c), black[c] + 0.05)
        }
        return (black, white)
    }
}

// MARK: - Point resolution

enum PointResolver {
    typealias Points = (black: SIMD3<Float>, white: SIMD3<Float>)

    /// How far (density) a frame's own point may sit from the roll's before it is treated as a
    /// measurement fault. Frames of one roll share film, development and scan setup, so their
    /// black and white points differ by scene, but not by more than this; a frame point far
    /// outside it (e.g. white 6.0 D from noise in a dense sky) is clamped to the limit.
    static let frameDeviationLimit: Float = 0.6

    static func limited(_ p: Points, roll: RollAnalysis) -> Points {
        let l = SIMD3<Float>(repeating: frameDeviationLimit)
        let black = simd_clamp(p.black, roll.dBlack - l, roll.dBlack + l)
        let white = simd_max(simd_clamp(p.white, roll.dWhite - l, roll.dWhite + l), black + 0.05)
        return (black, white)
    }

    /// True if frame points `p` (as resolved, source `.frame`) sit on the roll limit in any channel.
    static func isAtLimit(_ p: Points, roll: RollAnalysis) -> Bool {
        let l = frameDeviationLimit
        for c in 0..<3 {
            if abs(abs(p.white[c] - roll.dWhite[c]) - l) < 1e-4 { return true }
            if abs(abs(p.black[c] - roll.dBlack[c]) - l) < 1e-4 { return true }
        }
        return false
    }

    /// Does `source` need this frame's own percentiles?
    static func needsFramePoints(_ source: PointSource, roll: RollAnalysis?) -> Bool {
        roll == nil || source != .roll
    }

    /// The black/white densities to use. Without a roll analysis every source falls back to
    /// the frame's own points.
    ///
    /// Roll colour: the colour part of each point (per-channel deviation from the mean over
    /// R, G, B) comes from the roll, so every frame gets the same colour balance. The level is
    /// then fitted to this frame so that no channel clips beyond the frame's own percentiles:
    /// white is raised until every channel's white ≥ the frame's, black lowered until every
    /// channel's black ≤ the frame's. A strongly coloured frame (sunset) keeps its colour —
    /// its dominant channel reaches white, the others stay below — instead of clipping.
    /// (An earlier version centred the level on the mean, which clipped the dominant channel.)
    static func resolve(_ source: PointSource, frame rawFrame: Points?, roll: RollAnalysis?) -> Points? {
        guard let roll else { return rawFrame }
        let frame = rawFrame.map { limited($0, roll: roll) }
        switch source {
        case .frame, .neutral:                  // neutral: see `automatic`
            return frame
        case .roll:
            return (roll.dBlack, roll.dWhite)
        case .rollColor:
            guard let frame else { return nil }
            // Analysed since 1.4: the balance comes from the roll's greys.
            if let axis = roll.neutral { return axis.points(enclosing: frame) }
            func mean(_ v: SIMD3<Float>) -> Float { (v.x + v.y + v.z) / 3 }
            let cBlack = roll.dBlack - SIMD3<Float>(repeating: mean(roll.dBlack))
            let cWhite = roll.dWhite - SIMD3<Float>(repeating: mean(roll.dWhite))
            let black = cBlack + SIMD3<Float>(repeating: (frame.black - cBlack).min())
            var white = cWhite + SIMD3<Float>(repeating: (frame.white - cWhite).max())
            white = simd_max(white, black + 0.05)
            return (black, white)
        }
    }

    /// Automatic points for a frame. The ONE place where preview, reference, thumbnails and
    /// export get them, so they all agree. `framed` (the cropped negative) and `base` are linear
    /// sRGB; `roll` must be in the frame's inversion space (`RollAnalysis.inSpace`).
    /// `neutralTrust` is how much grey the frame itself had (nil unless the source is Neutral).
    static func automatic(_ inv: Inversion, framed sRGB: CIImage, base sRGBBase: SIMD3<Float>,
                          roll: RollAnalysis?) -> (points: Points, neutralTrust: Float?)? {
        let framed = Pipeline.matrix(sRGB, inv.space.fromSRGB), base = inv.space.convert(sRGBBase)
        let roll = inv.standalone ? nil : roll
        let source = inv.effectiveSource
        guard source == .neutral else {
            let frame = needsFramePoints(source, roll: roll) ? Analyzer.densityPoints(framed, base: base) : nil
            return resolve(source, frame: frame, roll: roll).map { ($0, nil) }
        }
        guard let m = Analyzer.densityMeasurement(framed, base: base) else { return nil }
        let own = roll.map { limited(m.points, roll: $0) } ?? m.points
        // What to use where the frame has too little grey of its own.
        let fallback = roll?.neutral?.points(enclosing: own) ?? own
        guard let axis = NeutralAxis.fit(cells: m.cells, points: own) else { return (fallback, 0) }
        let p = axis.points(atGreenOf: own), t = axis.trust
        let black = fallback.black + (p.black - fallback.black) * t
        let white = simd_max(fallback.white + (p.white - fallback.white) * t, black + 0.05)
        return ((black, white), t)
    }
}

// MARK: - Fingerprints

/// Stable (across launches) short hash of an Encodable value — Swift's `Hasher` is seeded per
/// process, so it can't be stored. FNV-1a 64 over sorted-key JSON.
enum Fingerprint {
    static func of<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        guard let data = try? enc.encode(value) else { return "" }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in data {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return String(h, radix: 16)
    }

    /// Everything a frame's density histogram depends on.
    private struct FrameInputs: Encodable {
        let decode: DecodeSettings
        let geometry: Geometry
        let baseRect: CGRect?
        let rollBase: RollBase?
    }

    /// The decoder version is left out: an analysis stays valid when a macOS update brings a new
    /// one, because the roll keeps the old one.
    static func frame(_ recipe: EditRecipe, decode: DecodeSettings, rollBase: RollBase?) -> String {
        var decode = decode, rollBase = rollBase
        decode.rawVersion = nil
        rollBase?.decode.rawVersion = nil
        return of(FrameInputs(decode: decode, geometry: recipe.geometry,
                       baseRect: recipe.inversion.baseRect,
                       rollBase: recipe.inversion.baseRect == nil ? rollBase : nil))
    }
}
