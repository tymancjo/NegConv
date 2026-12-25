import Accelerate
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
    /// At most this many cells are measured (`Analyzer.densityMeasurement`); more changes the
    /// lines by about 0.01 D or less.
    static let maxCells = 6_000

    /// Find the neutral axis in a frame's density cells. `points` are its percentile points.
    ///
    /// Robust regression: starting from the line through the percentile points, shifted by
    /// several offsets (so a large coloured area can't capture every start), each cell is
    /// weighted by its distance from BOTH lines together and the window narrows from 0.10 to
    /// 0.03 D. Of all results the one with the most grey, evenly over the bands, wins.
    /// Returns nil only if the frame has no usable density range.
    static func fit(cells: [SIMD3<Float>], points p: Points) -> NeutralAxis? {
        let lo = p.black.y, hi = p.white.y
        guard hi - lo > 0.1, cells.count > 200 else { return nil }

        let toBand = Float(bands) / (hi - lo)
        let band = cells.map { min(max(Int(($0.y - lo) * toBand), 0), bands - 1) }
        var count = [Float](repeating: 0, count: bands)
        for b in band { count[b] += 1 }
        let need = max(3, 0.002 * Float(cells.count))
        let bandWeight = count.map { 1 / max($0, 2 * need) }
        let work = Workspace(cells: cells, band: band, bands: bands, weight: bandWeight)

        let s0 = SIMD2((p.white.x - p.black.x) / (hi - lo), (p.white.z - p.black.z) / (hi - lo))
        let o0 = SIMD2(p.black.x, p.black.z) - s0 * lo

        var best: (score: Float, axis: NeutralAxis)?
        for dr in [Float(-0.1), -0.05, 0, 0.05, 0.1] {
            for db in [Float(-0.2), -0.1, 0, 0.1, 0.2] {
                guard let (s, o) = refine(work, slope: s0, offset: o0 + SIMD2(dr, db))
                else { continue }
                let (trust, grey) = judge(work, count, need: need, slope: s, offset: o, points: p)
                let score = trust * grey
                if best == nil || score > best!.score {
                    best = (score, NeutralAxis(red: DensityLine(slope: s.x, offset: o.x),
                                               blue: DensityLine(slope: s.y, offset: o.y), trust: trust))
                }
            }
        }
        return best?.axis
    }

    /// The cells as one array per quantity, plus scratch space. The fit makes 200 passes over the
    /// cells while a frame opens, so it uses Accelerate, which is as fast in a Debug build.
    private final class Workspace {
        let n: Int
        /// Green density − 1 (centred: keeps Float sums accurate), red, blue, weight of the band.
        let x: [Float], red: [Float], blue: [Float], weight: [Float]
        /// Per band: 1 for its cells, else 0.
        let masks: [[Float]]
        var a: [Float], b: [Float], v: [Float], vx: [Float]

        init(cells: [SIMD3<Float>], band: [Int], bands: Int, weight w: [Float]) {
            n = cells.count
            x = cells.map { $0.y - 1 }
            red = cells.map(\.x)
            blue = cells.map(\.z)
            weight = band.map { w[$0] }
            var m = [[Float]](repeating: [Float](repeating: 0, count: cells.count), count: bands)
            for (i, b) in band.enumerated() { m[b][i] = 1 }
            masks = m
            a = [Float](repeating: 0, count: cells.count)
            b = a; v = a; vx = a
        }

        /// a, b = red's and blue's distance from the lines.
        func residuals(slope s: SIMD2<Float>, offset o: SIMD2<Float>) {
            let c = -(s + o)                            // −(s·(x + 1) + o) = −s·x + c
            vDSP.add(multiplication: (x, -s.x), c.x, result: &a)
            vDSP.add(a, red, result: &a)
            vDSP.add(multiplication: (x, -s.y), c.y, result: &b)
            vDSP.add(b, blue, result: &b)
        }
    }

    /// Iteratively re-weighted least squares (Tukey biweight on the joint red/blue distance).
    private static func refine(_ c: Workspace, slope: SIMD2<Float>,
                               offset: SIMD2<Float>) -> (SIMD2<Float>, SIMD2<Float>)? {
        var s = slope, o = offset
        for window in [Float(0.10), 0.07, 0.05, 0.04, 0.03, 0.03, 0.03, 0.03] {
            let k = 1 / (2 * (1.5 * window) * (1.5 * window))
            c.residuals(slope: s, offset: o)
            // v = band weight · max(1 − k·(a² + b²), 0)²
            vDSP.add(multiplication: (c.a, c.a), multiplication: (c.b, c.b), result: &c.v)
            vDSP.add(multiplication: (c.v, -k), 1, result: &c.v)
            vDSP.threshold(c.v, to: 0, with: .clampToThreshold, result: &c.v)
            vDSP.square(c.v, result: &c.v)
            vDSP.multiply(c.v, c.weight, result: &c.v)
            vDSP.multiply(c.v, c.x, result: &c.vx)
            let w = vDSP.sum(c.v), wx = vDSP.sum(c.vx), wxx = vDSP.dot(c.vx, c.x)
            let wy = SIMD2(vDSP.dot(c.v, c.red), vDSP.dot(c.v, c.blue))
            let wxy = SIMD2(vDSP.dot(c.vx, c.red), vDSP.dot(c.vx, c.blue))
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
    private static func judge(_ c: Workspace, _ count: [Float], need: Float,
                              slope s: SIMD2<Float>, offset o: SIMD2<Float>,
                              points p: Points) -> (trust: Float, grey: Float) {
        c.residuals(slope: s, offset: o)
        // v = 1 where both distances are below the tolerance, else 0.
        vDSP.absolute(c.a, result: &c.a)
        vDSP.absolute(c.b, result: &c.b)
        vDSP.maximum(c.a, c.b, result: &c.a)
        vDSP.limit(c.a, limit: tolerance, withOutputConstant: -0.5, result: &c.v)
        vDSP.add(0.5, c.v, result: &c.v)
        let near = c.masks.map { vDSP.dot($0, c.v) }
        var share: Float = 0, cover: Float = 0, grey: Float = 0
        for b in 0..<bands {
            share += near[b]
            cover += min(near[b] / need, 1)
            grey += near[b] / max(count[b], need) / Float(bands)
        }
        share /= Float(c.n)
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
