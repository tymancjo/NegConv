import Foundation
import simd

/// One channel's density as a straight line against green's: `D_c = slope · D_green + offset`.
struct DensityLine: Codable, Equatable {
    var slope: Float
    var offset: Float

    func at(_ green: Float) -> Float { slope * green + offset }
    /// The green density at which this channel reaches `d`.
    func green(for d: Float) -> Float { (d - offset) / slope }
}

/// The film's neutral axis: where GREY scene content lies in density space.
///
/// Why: on film, greys of every brightness fall close to one straight line when red (or blue)
/// density is plotted against green. The slopes differ from 1 because the dye layers have
/// different contrast (crossover), the offsets come from the light and the layer speeds.
/// Per-channel percentiles are set by whatever is most extreme in the picture, often something
/// coloured, and then greys get a cast. Reading red's and blue's black and white points off
/// these lines at green's points makes greys neutral from shadows to highlights, which a white
/// balance (one gain per channel) can't do.
///
/// Extra exposure moves a grey ALONG its line, so differently exposed frames of one roll share it.
struct NeutralAxis: Codable, Equatable {
    var red: DensityLine
    var blue: DensityLine
    /// 0 = no usable grey found … 1 = plenty of grey over a wide tonal range.
    var trust: Float

    typealias Points = (black: SIMD3<Float>, white: SIMD3<Float>)

    /// Densities of a neutral whose green density is `g`.
    func neutral(green g: Float) -> SIMD3<Float> { SIMD3(red.at(g), g, blue.at(g)) }

    /// Points on the axis at the frame's own green points.
    func points(atGreenOf p: Points) -> Points { Self.ordered(neutral(green: p.black.y), neutral(green: p.white.y)) }

    /// Points on the axis, moved along it until no channel clips beyond the frame's own points
    /// `p`: a sunset's dominant channel reaches white and the others stay below it.
    func points(enclosing p: Points) -> Points {
        let lo = min(p.black.y, red.green(for: p.black.x), blue.green(for: p.black.z))
        let hi = max(p.white.y, red.green(for: p.white.x), blue.green(for: p.white.z))
        return Self.ordered(neutral(green: lo), neutral(green: hi))
    }

    private static func ordered(_ black: SIMD3<Float>, _ white: SIMD3<Float>) -> Points {
        (black, simd_max(white, black + 0.05))
    }

    // MARK: - Fit

    /// Tonal bands along green. Each band counts the same, so a big snow field doesn't outweigh
    /// the few shadows.
    private static let bands = 16
    /// A cell this close to both lines (density) counts as grey when the result is judged.
    private static let tolerance: Float = 0.03
    /// At most this many cells are used; more changes the lines by about 0.01 D or less.
    private static let maxCells = 6_000

    /// Find the neutral axis in a frame's density cells. `points` are its percentile points.
    ///
    /// Robust regression: starting from the line through the percentile points, shifted by
    /// several offsets (so a large coloured area can't capture every start), each cell is
    /// weighted by its distance from BOTH lines together and the window narrows from 0.10 to
    /// 0.03 D. Of all results the one with the most grey, evenly over the bands, wins.
    /// Returns nil only if the frame has no usable density range.
    static func fit(cells all: [SIMD3<Float>], points p: Points) -> NeutralAxis? {
        let lo = p.black.y, hi = p.white.y
        guard hi - lo > 0.1, all.count > 200 else { return nil }
        let step = max(1, (all.count + maxCells - 1) / maxCells)
        let cells = stride(from: 0, to: all.count, by: step).map { all[$0] }

        let toBand = Float(bands) / (hi - lo)
        let band = cells.map { min(max(Int(($0.y - lo) * toBand), 0), bands - 1) }
        var count = [Float](repeating: 0, count: bands)
        for b in band { count[b] += 1 }
        let need = max(3, 0.002 * Float(cells.count))
        let bandWeight = count.map { 1 / max($0, 2 * need) }

        let s0 = SIMD2((p.white.x - p.black.x) / (hi - lo), (p.white.z - p.black.z) / (hi - lo))
        let o0 = SIMD2(p.black.x, p.black.z) - s0 * lo

        var best: (score: Float, axis: NeutralAxis)?
        for dr in [Float(-0.1), -0.05, 0, 0.05, 0.1] {
            for db in [Float(-0.2), -0.1, 0, 0.1, 0.2] {
                guard let (s, o) = refine(cells, band, bandWeight, slope: s0, offset: o0 + SIMD2(dr, db))
                else { continue }
                let (trust, grey) = judge(cells, band, count, need: need, slope: s, offset: o, points: p)
                let score = trust * grey
                if best == nil || score > best!.score {
                    best = (score, NeutralAxis(red: DensityLine(slope: s.x, offset: o.x),
                                               blue: DensityLine(slope: s.y, offset: o.y), trust: trust))
                }
            }
        }
        return best?.axis
    }

    /// Iteratively re-weighted least squares (Tukey biweight on the joint red/blue distance).
    private static func refine(_ cells: [SIMD3<Float>], _ band: [Int], _ bandWeight: [Float],
                               slope: SIMD2<Float>, offset: SIMD2<Float>) -> (SIMD2<Float>, SIMD2<Float>)? {
        var s = slope, o = offset
        for window in [Float(0.10), 0.07, 0.05, 0.04, 0.03, 0.03, 0.03, 0.03] {
            let k = 1 / (2 * (1.5 * window) * (1.5 * window))
            var w: Float = 0, wx: Float = 0, wxx: Float = 0
            var wy = SIMD2<Float>(), wxy = SIMD2<Float>()
            for i in cells.indices {
                let x = cells[i].y - 1                      // centred: keeps Float sums accurate
                let y = SIMD2(cells[i].x, cells[i].z)
                let r = y - (s * cells[i].y + o)
                let q = 1 - (r.x * r.x + r.y * r.y) * k
                guard q > 0 else { continue }
                let v = bandWeight[band[i]] * q * q
                w += v; wx += v * x; wxx += v * x * x
                wy += v * y; wxy += (v * x) * y
            }
            guard w > 1e-6 else { return nil }
            let mx = wx / w, my = wy / w
            let varX = wxx / w - mx * mx
            guard varX > 1e-4 else { return nil }           // all in one tone: no line to draw
            s = (wxy / w - mx * my) / varX
            o = my - s * (mx + 1)
        }
        guard s.x.isFinite, s.y.isFinite, o.x.isFinite, o.y.isFinite, s.min() > 0.1 else { return nil }
        return (s, o)
    }

    /// Trust = the weakest of: enough grey cells, spread over enough of the tonal range, slopes
    /// a colour negative can have, and points not far from the percentiles (a cap on the damage
    /// a wrong axis can do). Each fades in, so a small crop change can't flip the colour.
    private static func judge(_ cells: [SIMD3<Float>], _ band: [Int], _ count: [Float], need: Float,
                              slope s: SIMD2<Float>, offset o: SIMD2<Float>,
                              points p: Points) -> (trust: Float, grey: Float) {
        var near = [Float](repeating: 0, count: bands)
        for i in cells.indices {
            let r = simd_abs(SIMD2(cells[i].x, cells[i].z) - (s * cells[i].y + o))
            if r.max() < tolerance { near[band[i]] += 1 }
        }
        var share: Float = 0, cover: Float = 0, grey: Float = 0
        for b in 0..<bands {
            share += near[b]
            cover += min(near[b] / need, 1)
            grey += near[b] / max(count[b], need) / Float(bands)
        }
        share /= Float(cells.count)
        let atBlack = simd_abs(s * p.black.y + o - SIMD2(p.black.x, p.black.z))
        let atWhite = simd_abs(s * p.white.y + o - SIMD2(p.white.x, p.white.z))
        let reach = max(atBlack.max(), atWhite.max())
        let trust = [ramp(share, 0.03, 0.08), ramp(cover, 7, 10),
                     ramp(s.min(), 0.4, 0.5), ramp(s.max(), 2.2, 1.9),
                     ramp(reach, 0.45, 0.25)].min()!
        return (trust, grey)
    }

    /// 0 at `zero`, 1 at `one`, linear between.
    private static func ramp(_ x: Float, _ zero: Float, _ one: Float) -> Float {
        min(max((x - zero) / (one - zero), 0), 1)
    }

    // MARK: - Roll

    /// The roll's axis: trust-weighted median of the frames' lines, taken at two green densities
    /// (`black`, `white`: the roll's own green points). nil if fewer than 3 frames, or fewer
    /// than a third of them, show usable grey.
    static func combine(_ axes: [NeutralAxis], frameCount: Int, black: Float, white: Float) -> NeutralAxis? {
        let good = axes.filter { $0.trust >= 0.5 }
        guard good.count >= max(min(3, frameCount), (frameCount + 2) / 3), white - black > 0.1 else { return nil }
        func line(_ c: KeyPath<NeutralAxis, DensityLine>) -> DensityLine {
            let lo = weightedMedian(good.map { ($0[keyPath: c].at(black), $0.trust) })
            let hi = weightedMedian(good.map { ($0[keyPath: c].at(white), $0.trust) })
            let slope = (hi - lo) / (white - black)
            return DensityLine(slope: slope, offset: lo - slope * black)
        }
        let r = line(\.red), b = line(\.blue)
        guard r.slope > 0.1, b.slope > 0.1 else { return nil }
        return NeutralAxis(red: r, blue: b, trust: weightedMedian(good.map { ($0.trust, 1) }))
    }

    private static func weightedMedian(_ v: [(value: Float, weight: Float)]) -> Float {
        let s = v.sorted { $0.value < $1.value }
        let half = s.reduce(0) { $0 + $1.weight } / 2
        var sum: Float = 0
        for (i, e) in s.enumerated() {
            sum += e.weight
            if abs(sum - half) < 1e-5, i + 1 < s.count { return (e.value + s[i + 1].value) / 2 }
            if sum > half { return e.value }
        }
        return s[s.count - 1].value
    }
}
