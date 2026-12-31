import CoreGraphics
import Foundation
import simd

/// RAW decode settings. Keep these FIXED for a whole roll.
///
/// Why they barely matter for the final colour: film-base removal divides every pixel by the
/// sampled base RGB, and the base was decoded with the same gain/WB, so per-channel gains here
/// cancel out (raw·g / base·g = raw / base). What they do control is headroom: too much exposure
/// clips the bright rebate/highlights before inversion, which is unrecoverable.
struct DecodeSettings: Codable, Equatable {
    /// Fixed white balance in Kelvin. Deliberately NOT "as shot", so every frame of a roll
    /// is decoded identically.
    var temperature: Float = 5500
    var tint: Float = 0
    /// Linear gain applied by the RAW decoder, in EV.
    var exposureEV: Float = 0
    /// Positive (digital) frames only: ignore temperature/tint and use the camera's as-shot
    /// white balance from the RAW file. Never set on the roll's own settings.
    var asShot = false
    /// Positive (digital) frames only: CIRAWFilter noise reduction, 0…1. Always 0 for negatives.
    var luminanceNR: Float = 0
    var colorNR: Float = 0
    /// Positive (digital) frames only: remove colour fringes (FringeCorrector). nil = off, so it
    /// isn't written and the fingerprints of existing rolls stay valid.
    var removeFringes: Bool?
    /// Version of Apple's RAW decoder; nil = the one macOS uses by default (see `RawVersions`).
    var rawVersion: String?

    /// The decode a given frame is rendered from. Negatives use the roll's fixed settings;
    /// positive (digital) frames use their own white balance — as shot unless the user set a
    /// Kelvin value — and no decode exposure (brightness is the tone stage's job).
    func forFrame(_ r: EditRecipe) -> DecodeSettings {
        // A Single frame ignores the roll's settings and always uses the same fixed decode.
        guard r.isPositive else { return r.inversion.standalone ? DecodeSettings(rawVersion: r.rawVersion) : self }
        let nr = r.denoise.sanitized
        if let wb = r.rawWhiteBalance {
            return DecodeSettings(temperature: wb.temperature, tint: wb.tint, exposureEV: 0, asShot: false,
                                  luminanceNR: nr.luminance, colorNR: nr.color, removeFringes: r.removeFringes ? true : nil,
                                  rawVersion: r.rawVersion)
        }
        return DecodeSettings(temperature: 0, tint: 0, exposureEV: 0, asShot: true,
                              luminanceNR: nr.luminance, colorNR: nr.color, removeFringes: r.removeFringes ? true : nil,
                              rawVersion: r.rawVersion)
    }
}

/// What the RAW file is: a camera scan of a colour negative (inverted), or an ordinary digital
/// photo (positive: no film-base division, no inversion).
enum SourceKind: String, Codable, CaseIterable, Identifiable {
    case negative, positive
    var id: Self { self }
    var label: String { self == .negative ? "Negative" : "Positive" }
}

/// Noise reduction for positive (digital) frames, done by Apple's RAW decoder
/// (CIRAWFilter luminance / colour NR), 0…1 each. Negatives never use it: their grain is the image.
struct Denoise: Codable, Equatable {
    var luminance: Float = 0
    var color: Float = 0

    var isIdentity: Bool { luminance <= 0 && color <= 0 }
    var sanitized: Denoise {
        Denoise(luminance: min(max(luminance, 0), 1), color: min(max(color, 0), 1))
    }
}

/// Per-frame RAW white balance for positive (digital) frames, in the decoder's own units.
/// Applied by CIRAWFilter in camera space before the colour matrix — the colorimetrically right
/// place for a large white-balance change (a gain after the matrix is only right for small ones).
struct RawWhiteBalance: Codable, Equatable {
    var temperature: Float
    var tint: Float
}

/// Frame geometry. Rotation is applied first, then the horizontal flip, then the crop.
/// Flip and crop are defined in the *displayed* orientation, so the UI behaves intuitively.
struct Geometry: Codable, Equatable {
    /// Clockwise quarter turns of the source image, 0...3.
    var quarterTurns: Int = 0
    /// Mirror left↔right (for frames shot through the base side).
    var flipHorizontal = false
    /// Crop in normalised coordinates of the oriented image, y-up (Core Image convention).
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Fine rotation in degrees, counter-clockwise positive, applied in the displayed orientation
    /// (after the 90° turns and flip) around the frame centre, on the same canvas.
    var straighten: Float = 0

    static let minCropSize: CGFloat = 0.05

    /// Largest centred rectangle with the frame's own aspect that stays inside the frame after
    /// rotating by `degrees` — as a fraction of the frame size. `aspect` = width / height.
    static func validScale(degrees: Float, aspect: CGFloat) -> CGFloat {
        let a = abs(CGFloat(degrees) * .pi / 180)
        let w = aspect, h: CGFloat = 1
        let c = cos(a), s = sin(a)
        return min(w / (w * c + h * s), h / (w * s + h * c))
    }

    /// Set the straighten angle and pull the crop inside the area with real image content,
    /// so no empty corners are exported.
    mutating func setStraighten(_ degrees: Float, aspect: CGFloat) {
        straighten = max(-45, min(45, degrees))
        let k = Self.validScale(degrees: straighten, aspect: aspect)
        let valid = CGRect(x: (1 - k) / 2, y: (1 - k) / 2, width: k, height: k)
        let inside = crop.intersection(valid)
        crop = (inside.isNull || inside.width < Self.minCropSize || inside.height < Self.minCropSize)
            ? valid : inside
    }

    // MARK: Normalised-rect transforms (y-up, unit square)

    /// (u, v) → (v, 1 − u)
    static func rotatedCW(_ r: CGRect) -> CGRect {
        CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width)
    }
    /// (u, v) → (1 − v, u)
    static func rotatedCCW(_ r: CGRect) -> CGRect {
        CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width)
    }
    static func flippedH(_ r: CGRect) -> CGRect {
        CGRect(x: 1 - r.maxX, y: r.minY, width: r.width, height: r.height)
    }

    /// Source (as decoded) normalised rect → displayed (oriented) normalised rect.
    func orientedRect(fromSource r: CGRect) -> CGRect {
        var o = r
        for _ in 0..<(((quarterTurns % 4) + 4) % 4) { o = Self.rotatedCW(o) }
        if flipHorizontal { o = Self.flippedH(o) }
        return o
    }

    /// Displayed (oriented) normalised rect → source normalised rect.
    func sourceRect(fromOriented r: CGRect) -> CGRect {
        var s = r
        if flipHorizontal { s = Self.flippedH(s) }
        for _ in 0..<(((quarterTurns % 4) + 4) % 4) { s = Self.rotatedCCW(s) }
        return s
    }

    // MARK: Point mapping (framed = what the user sees after straighten + crop)

    /// Rotate a normalised canvas point about the centre by `degrees` (CCW), respecting the
    /// canvas aspect (width / height) so the rotation is rigid in pixel space.
    static func rotate(_ p: CGPoint, degrees: Float, aspect: CGFloat) -> CGPoint {
        guard abs(degrees) > 0.0001 else { return p }
        let a = CGFloat(degrees) * .pi / 180
        let x = (p.x - 0.5) * aspect, y = p.y - 0.5
        let xr = x * cos(a) - y * sin(a), yr = x * sin(a) + y * cos(a)
        return CGPoint(x: xr / aspect + 0.5, y: yr + 0.5)
    }

    /// Framed (cropped, displayed) normalised point → source normalised point.
    /// `aspect` = oriented canvas width / height.
    func sourcePoint(fromFramed p: CGPoint, aspect: CGFloat) -> CGPoint {
        var q = CGPoint(x: crop.minX + p.x * crop.width, y: crop.minY + p.y * crop.height)
        q = Self.rotate(q, degrees: -straighten, aspect: aspect)
        return sourceRect(fromOriented: CGRect(origin: q, size: .zero)).origin
    }

    /// Source normalised point → framed normalised point.
    func framedPoint(fromSource s: CGPoint, aspect: CGFloat) -> CGPoint {
        var q = orientedRect(fromSource: CGRect(origin: s, size: .zero)).origin
        q = Self.rotate(q, degrees: straighten, aspect: aspect)
        return CGPoint(x: (q.x - crop.minX) / crop.width, y: (q.y - crop.minY) / crop.height)
    }

    // MARK: Edits

    /// Rotate what the user sees by 90° clockwise. With a flip active, a clockwise turn of the
    /// displayed image is a counter-clockwise turn of the source (F·Rcw = Rccw·F).
    mutating func rotateClockwise() {
        quarterTurns = (quarterTurns + (flipHorizontal ? 3 : 1)) % 4
        crop = Self.rotatedCW(crop)
    }

    mutating func rotateCounterClockwise() {
        quarterTurns = (quarterTurns + (flipHorizontal ? 1 : 3)) % 4
        crop = Self.rotatedCCW(crop)
    }

    mutating func toggleFlip() {
        flipHorizontal.toggle()
        crop = Self.flippedH(crop)
        straighten = -straighten          // a mirrored tilt tilts the other way
    }
}

/// Film-base removal and density inversion parameters.
struct Inversion: Codable, Equatable {
    /// Where the film base was sampled, normalised in SOURCE (unrotated) coordinates, y-up,
    /// so it survives later rotation/flip.
    var baseRect: CGRect?
    /// Linear RGB of the film base under the current decode settings.
    var base: SIMD3<Float>?
    /// Density (above base) that maps to black, per channel.
    var dBlack = SIMD3<Float>(repeating: 0.1)
    /// Density (above base) that maps to white, per channel.
    var dWhite = SIMD3<Float>(repeating: 1.2)
    /// Output dynamic range in log10 units (2.0 ≈ 6.6 stops). Higher = flatter, lower = punchier.
    var range: Float = 2.0
    /// When true, dBlack/dWhite are re-measured whenever base, crop or decode change.
    var autoPoints = true
    /// Where automatic points come from (ignored while `autoPoints` is false = manual).
    /// New frames default to roll colour; sidecars written before roll analysis load as `.frame`.
    var pointSource: PointSource = .rollColor
    /// "Single frame": converted on its own. Nothing comes from the roll: fixed default decode,
    /// no roll base, no roll analysis, and the frame is left out of the analysis. Without a base
    /// sample the clearest film inside the crop stands in (`Analyzer.clearestFilm`).
    var standalone = false
    /// Primaries of the inversion. `dBlack` and `dWhite` are densities in this space; `base` is
    /// always stored in linear sRGB.
    var space: InversionSpace = .rec2020

    /// The source actually used: a Single frame can't use the roll sources.
    var effectiveSource: PointSource {
        standalone && (pointSource == .roll || pointSource == .rollColor) ? .neutral : pointSource
    }

    var isReady: Bool { base != nil }
}

/// Primaries the density inversion runs in. The pipeline before and after stays linear sRGB; only
/// base division, density and the per-channel curves happen in this space.
///
/// Why it matters: in narrow sRGB primaries a saturated red lands far outside the greys' range,
/// red's density span is small and its curve steep, so strong reds come out much too bright.
/// Wide Rec. 2020 primaries keep the three channels closer together. Greys are the same in both
/// (both D65, matrix rows sum to 1).
enum InversionSpace: String, Codable, CaseIterable, Identifiable {
    /// NegConv up to 1.3. Sidecars without this key load as sRGB, so edited frames keep their look.
    case srgb
    case rec2020

    var id: Self { self }
    var label: String { self == .srgb ? "sRGB (old)" : "Rec. 2020" }

    /// Linear sRGB → this space, as rows (nil = identity).
    var fromSRGB: [SIMD3<Float>]? {
        self == .srgb ? nil : [SIMD3(0.627403896, 0.329283038, 0.043313066),
                               SIMD3(0.069097289, 0.919540395, 0.011362316),
                               SIMD3(0.016391439, 0.088013308, 0.895595253)]
    }

    /// This space → linear sRGB, as rows (nil = identity).
    var toSRGB: [SIMD3<Float>]? {
        self == .srgb ? nil : [SIMD3(1.660491002, -0.587641139, -0.072849863),
                               SIMD3(-0.124550475, 1.132899897, -0.008349422),
                               SIMD3(-0.018150763, -0.100578898, 1.118729661)]
    }

    /// A linear sRGB colour (e.g. the film base) in this space.
    func convert(_ v: SIMD3<Float>) -> SIMD3<Float> {
        guard let m = fromSRGB else { return v }
        return SIMD3(simd_dot(m[0], v), simd_dot(m[1], v), simd_dot(m[2], v))
    }
}

/// Source of the automatic black/white density points.
enum PointSource: String, Codable, CaseIterable, Identifiable {
    /// This frame's own 0.3 % / 99.7 % percentiles (content decides the colour balance).
    case frame
    /// Percentiles corrected so that this frame's grey content is neutral from shadows to
    /// highlights (see `NeutralAxis`). With little grey: the roll's axis, else the percentiles.
    case neutral
    /// The roll's points (median of the frames' points): identical inversion for every frame.
    case roll
    /// Colour balance from the roll (its neutral axis, once analysed), density level from the frame.
    case rollColor

    var id: Self { self }
    var label: String {
        switch self {
        case .frame: "Frame"
        case .neutral: "Neutral"
        case .roll: "Roll"
        case .rollColor: "Roll colour"
        }
    }
}

/// Levels for one channel (or master), on γ 2.2-encoded values.
struct ChannelLevels: Codable, Equatable {
    var black: Float = 0
    var white: Float = 1
    /// Midtone: > 1 brightens, < 1 darkens (Photoshop convention).
    var gamma: Float = 1
}

struct Levels: Codable, Equatable {
    var master = ChannelLevels()
    var red = ChannelLevels()
    var green = ChannelLevels()
    var blue = ChannelLevels()
}

/// Positive adjustments after inversion.
struct Tone: Codable, Equatable {
    /// Linear exposure, in EV.
    var exposureEV: Float = 0
    /// White balance in log2 gain units: red × 2^(T+M), blue × 2^(−T+M), green × 1.
    /// Temperature T > 0 is warmer; tint M > 0 is more magenta.
    var temperature: Float = 0
    var tint: Float = 0
    var levels = Levels()
    /// −1…+1. Exposure change for bright tones (≈ +1 EV and above), in linear light before the
    /// paper / base curve: negative pulls highlights down (recovery), positive brightens them.
    var highlights: Float = 0
    /// −1…+1. Exposure change for dark tones (centred ≈ 2.5 EV below mid-grey).
    var shadows: Float = 0
    /// −1…+1. Same maths as a layer's Contrast (they add up): slope around mid-grey in log light,
    /// before the paper / base curve.
    var contrast: Float = 0
    /// −1…+1. Local contrast of medium-size detail (branches, ridges, clouds), edge-aware, before
    /// the paper / base curve. Adds up with the layers' Clarity.
    var clarity: Float = 0

    /// Linear per-channel gain = exposure × white balance.
    var gain: SIMD3<Float> {
        let e = powf(2, exposureEV)
        return SIMD3(e * powf(2, temperature + tint), e, e * powf(2, -temperature + tint))
    }

    /// White balance that makes `sample` (linear RGB) neutral.
    static func whiteBalance(neutralizing sample: SIMD3<Float>) -> (temperature: Float, tint: Float)? {
        guard sample.min() > 0 else { return nil }
        let a = log2f(sample.y / sample.x)      // wanted log2 red gain
        let b = log2f(sample.y / sample.z)      // wanted log2 blue gain
        guard a.isFinite, b.isFinite else { return nil }
        return ((a - b) / 2, (a + b) / 2)
    }
}

/// Per-band colour adjustments (HSL mixer). Arrays are indexed by `ColorMix.Band`.
struct ColorMix: Codable, Equatable {
    enum Band: Int, CaseIterable, Identifiable {
        case red, orange, yellow, green, aqua, blue, purple, magenta
        var id: Int { rawValue }
        /// Band centre hue in degrees (must match the kernel).
        var centre: Double { [0, 30, 60, 120, 180, 225, 270, 315][rawValue] }
        var name: String { ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"][rawValue] }

        /// Nearest band to a hue (degrees).
        static func nearest(to hue: Double) -> Band {
            allCases.min { a, b in
                func d(_ c: Double) -> Double { let x = abs(hue - c).truncatingRemainder(dividingBy: 360); return min(x, 360 - x) }
                return d(a.centre) < d(b.centre)
            }!
        }
    }

    /// Hue shift in degrees (±30).
    var hue = [Float](repeating: 0, count: 8)
    /// Saturation change, −1…1 (−1 = grey, +1 = double).
    var saturation = [Float](repeating: 0, count: 8)
    /// Luminance change, −1…1 (±50 % brightness).
    var luminance = [Float](repeating: 0, count: 8)

    var isIdentity: Bool { self == ColorMix() }

    func isModified(_ b: Band) -> Bool {
        hue[b.rawValue] != 0 || saturation[b.rawValue] != 0 || luminance[b.rawValue] != 0
    }

    mutating func reset(_ b: Band) {
        hue[b.rawValue] = 0; saturation[b.rawValue] = 0; luminance[b.rawValue] = 0
    }

    /// Guard against malformed sidecars.
    var sanitized: ColorMix {
        func fix(_ a: [Float]) -> [Float] { a.count == 8 ? a : Array((a + Array(repeating: 0, count: 8)).prefix(8)) }
        return ColorMix(hue: fix(hue), saturation: fix(saturation), luminance: fix(luminance))
    }
}

/// Print / paper stage: turns the scene-linear positive into a print-like tone, applied after
/// exposure and white balance, before levels.
///
/// Model, in natural-log units (Y = ln reflectance, X = ln(linear / 0.18)):
///   straight line   Y = grade · X + ln 0.18          (mid-grey stays at 18 %; grade = log-log contrast)
///   shoulder        Y = −softmax(−Y, 0; shoulder)    (highlights roll into paper white instead of clipping)
///   toe             Y =  softmax(Y, Yb; toe)         (shadows roll into paper black, Yb = −blackDensity · ln 10)
/// where softmax(a, b; s) = b + s · ln(1 + e^((a − b)/s)). Same curve on R, G and B, so neutrals stay
/// neutral; saturated highlights desaturate a little as they roll off, like a real print.
/// Brightness is set with Exposure (a gain before the curve is the same as print exposure).
struct Paper: Codable, Equatable {
    var enabled = false
    /// Contrast (slope through mid-grey in log-log). 1 = unchanged midtone contrast.
    var grade: Float = 1.2
    /// Paper black density above paper white: ≈ 2.05 glossy, 1.85 satin/pearl, 1.6 matte (lifted blacks).
    var blackDensity: Float = 2.05
    /// Highlight roll-off softness (ln units). Larger = gentler shoulder, dimmer near-whites.
    var shoulder: Float = 0.25
    /// Shadow roll-off softness (ln units). Larger = longer toe, more open shadows near black.
    var toe: Float = 0.5
    /// Exposure shift into the curve, in EV (0 for prints). The digital base curve uses it so
    /// a camera's linear decode (mid-grey well below 18 %) lands where Apple's rendering puts it.
    var offsetEV: Float = 0
    /// Which tone curve: the parametric filmic curve above, the same curve as
    /// Slide, or AgX (the last two on positive frames only).
    var curve: BaseCurve = .filmic
    /// AgX look (ASC CDL after the AgX sigmoid). Ignored by the filmic curve.
    var look: AgXLook = .none

    static let soft = Paper(enabled: true, grade: 1.0)
    static let normal = Paper(enabled: true, grade: 1.2)
    static let hard = Paper(enabled: true, grade: 1.5)
    /// Default "base look" for positive (digital) frames: a filmic curve fitted to Apple's
    /// default RAW rendering (see `NegConv_positive_plan.md`), so a linear decode doesn't look
    /// flat and dark. Fully editable — it is just the paper stage with other defaults.
    static let digital = Paper(enabled: true, grade: 1.15, blackDensity: 2.2,
                               shoulder: 0.3, toe: 0.45, offsetEV: 0.6)

    /// AgX base look for positive frames: same input offset as `digital`, so mid-grey lands at
    /// the same brightness (≈ 29 %) and only the highlight / colour behaviour changes.
    static let agx = Paper(enabled: true, offsetEV: 0.6, curve: .agx)

    /// Slide-film look for positive frames: the filmic curve with a steep middle, deep blacks and a
    /// little more colour. As with a real slide you expose for the lights or for the darks.
    static let slide = Paper(enabled: true, grade: 1.42, blackDensity: 2.8,
                             shoulder: 0.32, toe: 0.33, offsetEV: 0.6, curve: .slide)

    /// The Presence to apply with this curve: slide film brings 6 % more saturation.
    func presence(_ p: Presence) -> Presence {
        guard enabled, curve == .slide else { return p }
        var p = p
        p.saturation = (1 + p.saturation) * 1.06 - 1
        return p
    }

    /// A base curve's untouched look on a positive frame.
    static func base(_ curve: BaseCurve) -> Paper {
        switch curve {
        case .filmic: .digital
        case .slide: .slide
        case .agx: .agx
        }
    }

    /// ln of paper-black reflectance relative to paper white.
    var lnBlack: Float { -blackDensity * logf(10) }

    /// Same maths as the kernel, for the curve thumbnail and checks. Linear in, linear out
    /// (for AgX: the neutral axis, where the inset matrices cancel and saturation does nothing).
    func map(_ linear: Float) -> Float {
        if curve == .agx {
            let x = AgX.encode(max(linear, 1e-10) * exp2f(offsetEV))
            let y = AgX.sigmoid(x)
            let c = look.cdl
            let s = (c.slope.x + c.slope.y + c.slope.z) / 3            // grey-ish for the thumbnail
            return powf(max(y * s + c.offset, 0), c.power * 2.2)
        }
        func softplus(_ z: Float) -> Float { max(z, 0) + log1pf(expf(-abs(z))) }
        let x = logf(max(linear, 1e-6) / 0.18) + offsetEV * logf(2)
        let y = grade * x + logf(0.18)
        let h = max(shoulder, 0.01), t = max(toe, 0.01)
        let y1 = -h * softplus(-y / h)
        let yo = lnBlack + t * softplus((y1 - lnBlack) / t)
        return expf(yo)
    }
}

/// Global colour intensity, applied in OkLab (perceptual: chroma changes, lightness stays).
struct Presence: Codable, Equatable {
    /// −1…+1: chroma × (1 + saturation). −1 = black & white with unchanged lightness.
    var saturation: Float = 0
    /// −1…+1: like saturation, but weighted towards low-chroma colours and away from skin tones.
    var vibrance: Float = 0

    var isIdentity: Bool { saturation == 0 && vibrance == 0 }
}

/// Luminance-only unsharp mask: the last step of the positive, after presence.
struct Sharpen: Codable, Equatable {
    /// Strength, 0…3 (0–300 %). 0 = off.
    var amount: Float = 0
    /// Gaussian σ in FULL-RESOLUTION scan pixels. The preview scales it by its decode scale, so
    /// the effect is only exact at 1:1 (loupe / actual size) and in the export.
    var radius: Float = 0.8
    /// Luma differences below this many 8-bit levels are not sharpened (soft knee), so grain
    /// and smooth areas (sky, skin) stay clean while real edges get crisper.
    var threshold: Float = 3

    var isIdentity: Bool { amount <= 0 }

    static let radiusRange: ClosedRange<Float> = 0.3...3
}

/// A dust/scratch repair: a feathered disc at `center` is replaced by the disc at `source`.
/// Coordinates are normalised in the SOURCE (as-decoded) image, y-up, so spots stay glued to
/// the film when the frame is later rotated, flipped, straightened or re-cropped.
struct Spot: Codable, Equatable, Identifiable {
    var id = UUID()
    var center: CGPoint
    var source: CGPoint
    /// Radius as a fraction of the source image's long edge.
    var radius: CGFloat
    /// Brush stroke (hairs, scratches): polyline in SOURCE normalised coordinates, first point ==
    /// `center`. The whole stroke is cloned from the same offset (`source − center`).
    /// nil = a single disc (older sidecars decode as discs).
    var path: [CGPoint]? = nil

    var isStroke: Bool { (path?.count ?? 0) >= 2 }
    /// Where the spot/stroke ends (for ⇧-click straight lines).
    var end: CGPoint { path?.last ?? center }

    /// Move the spot so it starts at `c`, keeping the stroke shape and the given source offset.
    mutating func move(to c: CGPoint, sourceOffset o: CGVector) {
        let dx = c.x - center.x, dy = c.y - center.y
        path = path?.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        center = c
        source = CGPoint(x: c.x + o.dx, y: c.y + o.dy)
    }
}

/// How raised Shadows open a digital photo. Stored in recipes.
enum ShadowStyle: String, Codable, CaseIterable, Identifiable {
    /// Lifts the more the deeper, and removes noise and stray light where it lifts.
    case smart
    /// Up to +1.5 EV around −2.5 EV, noise included (before 1.6).
    case classic
    var id: String { rawValue }
    var title: String { self == .smart ? "Smart" : "Classic" }
}

/// Per-image, non-destructive edit state. Saved as a JSON sidecar
/// (`<name>.NEF.negconv.json`) from milestone 6.
struct EditRecipe: Codable, Equatable {
    var version = 2
    var geometry = Geometry()
    var inversion = Inversion()
    var tone = Tone()
    var paper = Paper()
    var curves = Curves()
    var color = ColorMix()
    var presence = Presence()
    /// Positive frames: black & white conversion (ignored for negatives).
    var blackWhite = BlackWhite()
    var sharpen = Sharpen()
    var spots: [Spot] = []
    /// Local adjustment layers (graduated, radial or whole-picture masks), applied in order.
    var layers: [AdjustLayer] = []
    /// Per-frame shooting data (analog), written into exports. Not part of the rendering.
    var meta = FrameMetadata()
    /// Negative scan (default) or ordinary digital photo.
    var source: SourceKind = .negative
    /// Positive frames: RAW white balance in Kelvin / tint; nil = as shot.
    var rawWhiteBalance: RawWhiteBalance? = nil
    /// Positive frames: RAW-decoder noise reduction (ignored for negatives).
    var denoise = Denoise()
    /// Positive frames: generated film grain (ignored for negatives).
    var grain = Grain()
    /// Positive frames: primaries the base curve and the colour mixer work in. Rec. 2020 comes
    /// with the 1.5 highlight roll-off and gamut fit; sRGB is the rendering up to 1.4.
    var toneSpace: InversionSpace = .rec2020

    /// Positive frames: how raised Shadows work. Classic is the rendering up to 1.5.
    var shadowStyle: ShadowStyle = .smart
    /// Positive frames: move the red and blue the lens drew at a slightly different size back onto
    /// green (ignored for negatives).
    var removeFringes = false
    /// Frames with a decode of their own: version of Apple's RAW decoder; nil = the one macOS
    /// uses by default (see `RawVersions`). The other negatives share their roll's, in `DecodeSettings`.
    var rawVersion: String?

    /// Digital photos and Single frames don't use the roll's decode settings.
    var usesOwnDecode: Bool { isPositive || inversion.standalone }

    /// Raised Shadows, global or in a layer, need the clean copy of the decode (ShadowCleaner).
    var liftsShadows: Bool { isPositive && shadowStyle == .smart && raisesShadows }
    var raisesShadows: Bool { tone.shadows > 0 || layers.contains { $0.isActive && $0.shadows > 0 } }

    /// Rendered with the 1.5 positive pipeline.
    var isWide: Bool { isPositive && toneSpace == .rec2020 }
    var isPositive: Bool { source == .positive }
    /// Can be rendered as a finished picture: a positive always, a negative once it has a base.
    var isRenderable: Bool { isPositive || inversion.isReady }
}

// MARK: - Tolerant decoding
// Missing keys fall back to defaults, so sidecars written by older versions keep loading
// as new fields are added. (Encoding stays synthesized.)

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

extension DecodeSettings {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DecodeSettings()
        self.init(temperature: c.value(.temperature, d.temperature),
                  tint: c.value(.tint, d.tint),
                  exposureEV: c.value(.exposureEV, d.exposureEV),
                  asShot: c.value(.asShot, d.asShot),
                  luminanceNR: c.value(.luminanceNR, d.luminanceNR),
                  colorNR: c.value(.colorNR, d.colorNR),
                  removeFringes: c.value(.removeFringes, d.removeFringes),
                  rawVersion: c.value(.rawVersion, d.rawVersion))
    }
}

extension Geometry {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Geometry()
        self.init(quarterTurns: c.value(.quarterTurns, d.quarterTurns),
                  flipHorizontal: c.value(.flipHorizontal, d.flipHorizontal),
                  crop: c.value(.crop, d.crop),
                  straighten: c.value(.straighten, d.straighten))
    }
}

extension Inversion {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Inversion()
        self.init(baseRect: c.value(.baseRect, d.baseRect),
                  base: c.value(.base, d.base),
                  dBlack: c.value(.dBlack, d.dBlack),
                  dWhite: c.value(.dWhite, d.dWhite),
                  range: c.value(.range, d.range),
                  autoPoints: c.value(.autoPoints, d.autoPoints),
                  pointSource: c.value(.pointSource, PointSource.frame),   // pre-roll sidecars
                  standalone: c.value(.standalone, d.standalone),
                  space: c.value(.space, InversionSpace.srgb))              // before 1.4
    }
}

extension ChannelLevels {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ChannelLevels()
        self.init(black: c.value(.black, d.black), white: c.value(.white, d.white),
                  gamma: c.value(.gamma, d.gamma))
    }
}

extension Levels {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Levels()
        self.init(master: c.value(.master, d.master), red: c.value(.red, d.red),
                  green: c.value(.green, d.green), blue: c.value(.blue, d.blue))
    }
}

extension Tone {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Tone()
        self.init(exposureEV: c.value(.exposureEV, d.exposureEV),
                  temperature: c.value(.temperature, d.temperature),
                  tint: c.value(.tint, d.tint),
                  levels: c.value(.levels, d.levels),
                  highlights: c.value(.highlights, d.highlights),
                  shadows: c.value(.shadows, d.shadows),
                  contrast: c.value(.contrast, d.contrast),
                  clarity: c.value(.clarity, d.clarity))
    }
}

extension EditRecipe {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EditRecipe()
        self.init(version: c.value(.version, d.version),
                  geometry: c.value(.geometry, d.geometry),
                  inversion: c.value(.inversion, d.inversion),
                  tone: c.value(.tone, d.tone),
                  paper: c.value(.paper, d.paper),
                  curves: c.value(.curves, d.curves),
                  color: c.value(.color, d.color).sanitized,
                  presence: c.value(.presence, d.presence),
                  blackWhite: c.value(.blackWhite, d.blackWhite),
                  sharpen: c.value(.sharpen, d.sharpen),
                  spots: c.value(.spots, d.spots),
                  layers: c.value(.layers, d.layers),
                  meta: c.value(.meta, d.meta),
                  source: c.value(.source, d.source),
                  rawWhiteBalance: c.value(.rawWhiteBalance, d.rawWhiteBalance),
                  denoise: c.value(.denoise, d.denoise),
                  grain: c.value(.grain, d.grain),
                  toneSpace: c.value(.toneSpace, InversionSpace.srgb),      // before 1.5
                  shadowStyle: c.value(.shadowStyle, d.shadowStyle),
                  removeFringes: c.value(.removeFringes, d.removeFringes),
                  rawVersion: c.value(.rawVersion, d.rawVersion))
        // Written before 1.5 but never edited (e.g. by Set Whole Roll to Positive): no look to keep.
        if isPositive, !c.contains(.toneSpace), isUntouched { toneSpace = .rec2020 }
        // Before 1.6: frames with raised Shadows keep their look, for the others nothing changes.
        if !c.contains(.shadowStyle), isPositive, raisesShadows { shadowStyle = .classic }
    }
}

extension ColorMix {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ColorMix()
        self.init(hue: c.value(.hue, d.hue),
                  saturation: c.value(.saturation, d.saturation),
                  luminance: c.value(.luminance, d.luminance))
        self = self.sanitized
    }
}

extension Presence {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Presence()
        self.init(saturation: c.value(.saturation, d.saturation),
                  vibrance: c.value(.vibrance, d.vibrance))
    }
}

extension Sharpen {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Sharpen()
        self.init(amount: c.value(.amount, d.amount),
                  radius: c.value(.radius, d.radius),
                  threshold: c.value(.threshold, d.threshold))
    }
}

extension Paper {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Paper()
        self.init(enabled: c.value(.enabled, d.enabled),
                  grade: c.value(.grade, d.grade),
                  blackDensity: c.value(.blackDensity, d.blackDensity),
                  shoulder: c.value(.shoulder, d.shoulder),
                  toe: c.value(.toe, d.toe),
                  offsetEV: c.value(.offsetEV, d.offsetEV),
                  curve: c.value(.curve, d.curve),
                  look: c.value(.look, d.look))
    }
}

extension EditRecipe {
    /// Only what affects pixels — for render/histogram cache keys, so typing shooting data
    /// doesn't re-render anything.
    var rendering: EditRecipe {
        var r = self
        r.meta = FrameMetadata()
        return r
    }

    /// The frame as if it had just been opened: every adjustment back to its default. Keeps the
    /// negative/positive mode (with its base curve) and the shooting data, which isn't an edit.
    var fresh: EditRecipe {
        var r = AppModel.switched(EditRecipe(), to: source)
        r.meta = meta
        return r
    }

    /// Has the user changed anything? A negative also counts once it has its own film base.
    var countsAsEdited: Bool {
        if !isPositive, inversion.baseRect != nil || inversion.base != nil { return true }
        return !isUntouched
    }

    /// No adjustment made. Ignores the inversion (its points are measured automatically) and the
    /// rendering version.
    var isUntouched: Bool {
        var a = rendering, b = fresh.rendering
        a.inversion = Inversion(); b.inversion = Inversion()
        a.version = 0; b.version = 0
        a.toneSpace = .rec2020; b.toneSpace = .rec2020
        a.shadowStyle = .smart; b.shadowStyle = .smart
        a.rawVersion = nil; b.rawVersion = nil
        return a == b
    }

    /// "Before" for the before/after view: the plain inversion (for a positive: the decode with
    /// its base curve). Keeps geometry, spots, film base
    /// and density points; resets exposure/WB, paper, levels, curves, colour mixer, presence,
    /// black & white, sharpening and grain.
    var before: EditRecipe {
        var r = self
        r.tone = Tone()
        if !isPositive { r.paper = Paper() }   // a positive's "before" keeps its base curve
        r.curves = Curves()
        r.color = ColorMix()
        r.presence = Presence()
        r.blackWhite = BlackWhite()
        r.sharpen = Sharpen()
        r.grain = Grain()
        r.layers = []
        return r
    }
}

// MARK: - AgX

/// Base tone curve choice. Raw values are stored in recipes and presets.
enum BaseCurve: String, Codable, CaseIterable, Identifiable {
    case filmic, slide, agx
    var id: String { rawValue }
    var title: String {
        switch self {
        case .filmic: "Standard"
        case .slide: "Slide"
        case .agx: "AgX"
        }
    }

    init(from decoder: Decoder) throws {   // unknown values (newer files) fall back to the default
        self = BaseCurve(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .filmic
    }
}

/// The looks Blender ships with AgX: ASC CDL (slope, offset, power) plus saturation, applied to
/// the display-encoded output of the AgX sigmoid.
enum AgXLook: String, Codable, CaseIterable, Identifiable {
    case none, punchy, golden
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: "Base"
        case .punchy: "Punchy"
        case .golden: "Golden"
        }
    }

    struct CDL { var slope: SIMD3<Float>; var offset: Float; var power: Float; var saturation: Float }

    var cdl: CDL {
        switch self {
        case .none:   CDL(slope: [1, 1, 1], offset: 0, power: 1, saturation: 1)
        case .punchy: CDL(slope: [1, 1, 1], offset: 0, power: 1.35, saturation: 1.4)
        case .golden: CDL(slope: [1, 0.9, 0.5], offset: 0, power: 0.8, saturation: 1.3)
        }
    }

    init(from decoder: Decoder) throws {
        self = AgXLook(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .none
    }
}

/// AgX constants (Troy Sobotka's AgX as used by Blender; the widely used "minimal" fit with a
/// 6th-order polynomial sigmoid). Input is linear Rec.709 / sRGB primaries, our working space.
/// Must match `agxTone` in NegKernels.metal.
/// Based on Benjamin Wrensch's MIT-licensed implementation; see THIRD_PARTY_NOTICES.md.
enum AgX {
    /// log2 range: mid-grey 0.18 −10 EV … +6.5 EV.
    static let minEV: Float = -12.47393
    static let maxEV: Float = 4.026069

    static func encode(_ v: Float) -> Float {
        (min(max(log2f(max(v, 1e-10)), minEV), maxEV) - minEV) / (maxEV - minEV)
    }

    static func sigmoid(_ x: Float) -> Float {
        let x2 = x * x, x4 = x2 * x2
        return 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4
            - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232
    }
}
