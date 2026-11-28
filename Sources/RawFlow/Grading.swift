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
}
