import Foundation

struct CurvePoint: Equatable, Hashable, Sendable, Codable {
    var x: Double
    var y: Double
    static let identity = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
}

enum Channel: Int, CaseIterable, Identifiable, Sendable {
    case rgb, red, green, blue
    var id: Int { rawValue }
    var label: String { ["RGB", L("红"), L("绿"), L("蓝")][rawValue] }
}

/// Five-point levels like Photos: black, shadows, midtones, highlights, white.
/// Each input handle maps to the output handle with the same index.
struct Levels: Equatable, Hashable, Sendable, Codable {
    static let stops = [0.0, 0.25, 0.5, 0.75, 1.0]
    var input = Levels.stops
    var output = Levels.stops
    var isIdentity: Bool { self == Levels() }
}

struct HSLAdjust: Equatable, Hashable, Sendable, Codable {
    var hue = 0.0, saturation = 0.0, luminance = 0.0, range = 1.0
    var isIdentity: Bool { hue == 0 && saturation == 0 && luminance == 0 }
}

/// Curves, levels and selective color. Baked into one 3D LUT per change.
struct ColorGrade: Equatable, Hashable, Sendable, Codable {
    var curves = Array(repeating: CurvePoint.identity, count: 4)   // indexed by Channel
    var levels = Array(repeating: Levels(), count: 4)
    var selective = Array(repeating: HSLAdjust(), count: 6)        // R Y G C B M
    var isIdentity: Bool { self == ColorGrade() }
}

enum Grading {
    static let lutSize = 33

    /// Monotone cubic (Fritsch–Carlson) through the points, flat outside the ends.
    static func spline(_ input: [CurvePoint]) -> (Double) -> Double {
        let p = input.sorted { $0.x < $1.x }
        guard p.count >= 2 else { return { $0 } }
        let n = p.count
        var d = [Double](repeating: 0, count: n - 1)
        for i in 0..<n - 1 { d[i] = (p[i + 1].y - p[i].y) / max(1e-6, p[i + 1].x - p[i].x) }
        var m = [Double](repeating: 0, count: n)
        m[0] = d[0]; m[n - 1] = d[n - 2]
        for i in 1..<n - 1 { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        for i in 0..<n - 1 where d[i] == 0 { m[i] = 0; m[i + 1] = 0 }
        for i in 0..<n - 1 where d[i] != 0 {
            let a = m[i] / d[i], b = m[i + 1] / d[i], s = a * a + b * b
            if s > 9 { let t = 3 / s.squareRoot(); m[i] = t * a * d[i]; m[i + 1] = t * b * d[i] }
        }
        return { x in
            if x <= p[0].x { return p[0].y }
            if x >= p[n - 1].x { return p[n - 1].y }
            var i = 0
            while i < n - 2 && x > p[i + 1].x { i += 1 }
            let h = p[i + 1].x - p[i].x, t = (x - p[i].x) / h
            let t2 = t * t, t3 = t2 * t
            return (2 * t3 - 3 * t2 + 1) * p[i].y + (t3 - 2 * t2 + t) * h * m[i]
                + (-2 * t3 + 3 * t2) * p[i + 1].y + (t3 - t2) * h * m[i + 1]
        }
    }

    static func levels(_ l: Levels) -> (Double) -> Double {
        if l.isIdentity { return { $0 } }
        let f = spline(zip(l.input, l.output).map { CurvePoint(x: $0, y: $1) })
        return { min(1, max(0, f($0))) }
    }

    /// RGBA float cube, red fastest, in sRGB-encoded values.
    static func lut(_ g: ColorGrade) -> Data {
        let n = lutSize
        let master = spline(g.curves[0])
        let masterLevels = levels(g.levels[0])
        var table = [[Double]](repeating: [], count: 3)
        for c in 0..<3 {
            let cv = spline(g.curves[c + 1])
            let lv = levels(g.levels[c + 1])
            table[c] = (0..<n).map { i in
                let v = masterLevels(lv(Double(i) / Double(n - 1)))
                return min(1, max(0, master(cv(v))))
            }
        }
        let sel = g.selective.allSatisfy(\.isIdentity) ? nil : g.selective
        var out = [Float](repeating: 1, count: n * n * n * 4)
        var k = 0
        for b in 0..<n {
            for gi in 0..<n {
                for r in 0..<n {
                    var c = (table[0][r], table[1][gi], table[2][b])
                    if let sel { c = selective(c, sel) }
                    out[k] = Float(c.0); out[k + 1] = Float(c.1); out[k + 2] = Float(c.2)
                    k += 4
                }
            }
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// +4 EV (`16.0` linear) in C1-smooth curve space (`[0, 1]` = sRGB OETF, `(1, 1.5]` = log HDR).
    static let hdrMaxCurve: Double = 1.5
    static let hdrLogA: Double = 0.125652252
    static let hdrLogB: Double = 3.498411910

    /// Spline over `[p.first.x, p.last.x]` with C1 tangent extrapolation outside the ends.
    static func hdrCurve(_ input: [CurvePoint]) -> (Double) -> Double {
        let p = input.sorted { $0.x < $1.x }
        guard p.count >= 2 else { return { $0 } }
        let base = spline(p)
        let x0 = p[0].x, y0 = p[0].y
        let xN = p[p.count - 1].x, yN = p[p.count - 1].y
        let span = max(1e-4, xN - x0)
        let d0 = min(0.04, span * 0.5), d1 = min(0.04, span * 0.5)
        let s0 = min(2.0, max(0.0, (base(x0 + d0) - y0) / d0))
        let s1 = min(2.5, max(0.15, (yN - base(xN - d1)) / d1))
        return { x in
            if x < x0 { return y0 + s0 * (x - x0) }
            if x > xN { return yN + s1 * (x - xN) }
            return base(x)
        }
    }

    /// 1D RGB curve + levels table covering `[0, hdrMaxCurve]` (+4 EV) with
    /// endpoint values & tangent slopes for extrapolation beyond +4 EV.
    static let identityTable1D: (lut: [SIMD4<Float>], y0: SIMD3<Float>, s0: SIMD3<Float>, y1: SIMD3<Float>, s1: SIMD3<Float>) = (
        lut: (0..<192).map { i in
            let v = Float(Double(i) / 191.0 * hdrMaxCurve)
            return SIMD4(v, v, v, 1)
        },
        y0: .zero, s0: SIMD3(1, 1, 1),
        y1: SIMD3(repeating: Float(hdrMaxCurve)), s1: SIMD3(1, 1, 1)
    )

    static func table1D(_ g: ColorGrade, size: Int = 192) -> (lut: [SIMD4<Float>], y0: SIMD3<Float>, s0: SIMD3<Float>, y1: SIMD3<Float>, s1: SIMD3<Float>) {
        let master = hdrCurve(g.curves[0])
        let masterLevels = levels(g.levels[0])
        let mLv1 = masterLevels(1.0)
        let mLvSlope = min(2.5, max(0.15, (mLv1 - masterLevels(0.96)) / 0.04))

        var eval: [(Double) -> Double] = []
        for c in 0..<3 {
            let cv = hdrCurve(g.curves[c + 1])
            let lv = levels(g.levels[c + 1])
            let lv1 = lv(1.0)
            let lvSlope = min(2.5, max(0.15, (lv1 - lv(0.96)) / 0.04))
            eval.append { x in
                let v1 = x <= 1.0 ? lv(x) : lv1 + lvSlope * (x - 1.0)
                let v2 = v1 <= 1.0 ? masterLevels(v1) : mLv1 + mLvSlope * (v1 - 1.0)
                return max(0.0, master(cv(v2)))
            }
        }
        var lut = [SIMD4<Float>](repeating: SIMD4(0, 0, 0, 1), count: size)
        for i in 0..<size {
            let x = Double(i) / Double(size - 1) * hdrMaxCurve
            lut[i] = SIMD4(Float(eval[0](x)), Float(eval[1](x)), Float(eval[2](x)), 1)
        }
        let maxX = hdrMaxCurve
        let y0 = SIMD3<Float>(Float(eval[0](0)), Float(eval[1](0)), Float(eval[2](0)))
        let y1 = SIMD3<Float>(Float(eval[0](maxX)), Float(eval[1](maxX)), Float(eval[2](maxX)))
        let s0 = SIMD3<Float>(
            Float(min(2.0, max(0.0, (eval[0](0.04) - eval[0](0)) / 0.04))),
            Float(min(2.0, max(0.0, (eval[1](0.04) - eval[1](0)) / 0.04))),
            Float(min(2.0, max(0.0, (eval[2](0.04) - eval[2](0)) / 0.04)))
        )
        let s1 = SIMD3<Float>(
            Float(min(2.5, max(0.15, (eval[0](maxX) - eval[0](maxX - 0.08)) / 0.08))),
            Float(min(2.5, max(0.15, (eval[1](maxX) - eval[1](maxX - 0.08)) / 0.08))),
            Float(min(2.5, max(0.15, (eval[2](maxX) - eval[2](maxX - 0.08)) / 0.08)))
        )
        return (lut, y0, s0, y1, s1)
    }

    static func selective(_ c: (Double, Double, Double), _ adj: [HSLAdjust]) -> (Double, Double, Double) {
        var (h, s, l) = rgbToHsl(c)
        guard s > 0.002 else { return c }
        let protect = min(1, s * 3)   // keep near-greys untouched
        var dh = 0.0, ds = 0.0, dl = 0.0
        for (i, a) in adj.enumerated() where !a.isIdentity {
            var d = abs(h - Double(i) * 60).truncatingRemainder(dividingBy: 360)
            if d > 180 { d = 360 - d }
            let width = 60 * max(0.1, a.range)
            guard d < width else { continue }
            let w = 0.5 * (1 + cos(.pi * d / width)) * protect
            dh += w * a.hue * 30
            ds += w * a.saturation
            dl += w * a.luminance
        }
        h = (h + dh + 360).truncatingRemainder(dividingBy: 360)
        s = min(1, max(0, s * (1 + ds)))
        l = min(1, max(0, l + dl * 0.3 * (dl > 0 ? 1 - l : l) * 2))
        return hslToRgb(h, s, l)
    }

    static func rgbToHsl(_ c: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = c
        let mx = max(r, g, b), mn = min(r, g, b), l = (mx + mn) / 2
        guard mx != mn else { return (0, 0, l) }
        let d = mx - mn
        let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
        var h: Double
        if mx == r { h = (g - b) / d + (g < b ? 6 : 0) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h *= 60
        return (h, s, l)
    }

    static func hslToRgb(_ h: Double, _ s: Double, _ l: Double) -> (Double, Double, Double) {
        guard s > 0 else { return (l, l, l) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s, p = 2 * l - q
        func f(_ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1 / 6 { return p + (q - p) * 6 * t }
            if t < 1 / 2 { return q }
            if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
            return p
        }
        let hh = h / 360
        return (f(hh + 1 / 3), f(hh), f(hh - 1 / 3))
    }
}

struct Histogram: Equatable, Sendable {
    var r: [Float], g: [Float], b: [Float], l: [Float]
    /// Fraction of bins representing `[0, 1]` SDR range (`1.0` when SDR, `< 1.0` when HDR includes headroom bins).
    var sdrSplit: Double = 1.0
    var peakHeadroomEV: Double = 0
    var hdrPixelRatio: Double = 0

    var sdrOnly: Histogram {
        guard sdrSplit < 0.999 else { return self }
        let n = max(2, Int((Double(l.count) * sdrSplit).rounded()))
        return Histogram(r: Array(r.prefix(n)), g: Array(g.prefix(n)),
                         b: Array(b.prefix(n)), l: Array(l.prefix(n)))
    }

    enum ExposureStatus: Equatable, Sendable {
        case underexposed
        case balanced
        case overexposed
    }

    struct ExposureAssessment: Equatable, Sendable {
        let status: ExposureStatus
        /// Suggested relative EV delta to add to `params.exposure` (0 when balanced).
        let suggestedDeltaEV: Double
    }

    /// Evaluates whether the rendered histogram appears underexposed, balanced, or overexposed,
    /// and computes a conservative relative EV delta suggestion.
    func exposureAssessment(hdr: Bool, headroomEV: Double) -> ExposureAssessment {
        let n = l.count
        guard n >= 8 else { return ExposureAssessment(status: .balanced, suggestedDeltaEV: 0) }
        let total = l.reduce(0.0) { $0 + Double($1) }
        guard total > 0 else { return ExposureAssessment(status: .balanced, suggestedDeltaEV: 0) }

        let maxCurve = sdrSplit < 0.999 ? Grading.hdrMaxCurve : 1.0
        var logSum = 0.0
        var cum = 0.0
        var p50U = 0.5
        var p90U = 0.9
        var p98U = 0.98
        var got50 = false, got90 = false, got98 = false

        let maxHeadroomLin = pow(2.0, max(0.0, headroomEV))
        var lumaHigh = 0.0
        var shadowCount = 0.0
        var rHigh = 0.0, gHigh = 0.0, bHigh = 0.0

        for i in 0..<n {
            let c = Double(l[i])
            let u = (Double(i) + 0.5) / Double(n) * maxCurve
            let lin = max(1e-4, HDRPipeline.curveToLinear(u))
            logSum += c * log(lin)
            cum += c
            let frac = cum / total
            if !got50, frac >= 0.50 { p50U = u; got50 = true }
            if !got90, frac >= 0.90 { p90U = u; got90 = true }
            if !got98, frac >= 0.98 { p98U = u; got98 = true }

            if u <= 0.12 { shadowCount += c }
            let isLumaHigh = hdr ? (lin >= maxHeadroomLin * 0.90) : (u >= 0.94)
            let isChanClip = hdr ? (lin >= maxHeadroomLin * 0.96) : (u >= 0.975)
            if isLumaHigh { lumaHigh += c }
            if isChanClip {
                if i < r.count { rHigh += Double(r[i]) }
                if i < g.count { gHigh += Double(g[i]) }
                if i < b.count { bHigh += Double(b[i]) }
            }
        }

        let geoMeanLin = exp(logSum / total)
        let lumaHighRatio = lumaHigh / total
        let chanClipRatio = max(rHigh, max(gHigh, bHigh)) / total
        let shadowRatio = shadowCount / total

        if (chanClipRatio >= 0.08 && p50U >= 0.42)
            || (lumaHighRatio >= 0.15 && p50U >= 0.48)
            || (geoMeanLin > 0.36 && p90U > 0.85) {
            let evFromMean = log2(0.20 / max(1e-4, geoMeanLin))
            let evFromClip = chanClipRatio >= 0.08 ? -min(1.5, 0.35 + chanClipRatio * 2.5) : -0.35
            let raw = min(evFromMean, evFromClip)
            let delta = (max(-2.5, min(-0.25, raw)) * 20.0).rounded() / 20.0
            return ExposureAssessment(status: .overexposed, suggestedDeltaEV: delta)
        }

        if (geoMeanLin < 0.085 && p90U < 0.72)
            || (shadowRatio > 0.55 && p50U < 0.28 && chanClipRatio < 0.02) {
            let evFromMean = log2(0.16 / max(1e-4, geoMeanLin))
            let p98Lin = max(0.05, HDRPipeline.curveToLinear(p98U))
            let maxSafeEV = hdr
                ? max(0.35, headroomEV - log2(max(1.0, p98Lin)))
                : max(0.35, -log2(min(1.0, max(0.1, p98Lin))))
            let raw = min(evFromMean, maxSafeEV)
            let delta = (max(0.25, min(2.5, raw)) * 20.0).rounded() / 20.0
            return ExposureAssessment(status: .underexposed, suggestedDeltaEV: delta)
        }

        return ExposureAssessment(status: .balanced, suggestedDeltaEV: 0)
    }
}
